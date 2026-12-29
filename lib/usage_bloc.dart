import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';

import 'data/app_database.dart';
import 'data/shared_preferences.dart';
import 'data/usage.dart';
import 'data/usage_store.dart';
import 'utils/app_names.dart';
import 'utils/ip_enricher.dart';
import 'utils/ip_tools.dart';
import 'utils/time_utils.dart';
import 'utils/usage_collectors.dart';

enum UsageCollectorState { starting, running, paused, needsSetup, unsupported, failed }

class UsageStatus {
  const UsageStatus(
    this.state, {
    this.source,
    this.message,
    this.since,
    this.lookups = true,
    this.hasDestinations = true,
    this.setup,
  });

  final UsageCollectorState state;

  /// Data source, e.g. "nettop".
  final String? source;
  final String? message;
  final DateTime? since;

  /// Whether destination lookups (country / owner) are enabled.
  final bool lookups;

  /// False where the OS only reports totals per app (Android): no domains or
  /// countries to show.
  final bool hasDestinations;

  /// What the user must do first ([UsageCollectorState.needsSetup]).
  final UsageSetup? setup;

  UsageStatus copyWith({bool? lookups}) => UsageStatus(
        state,
        source: source,
        message: message,
        since: since,
        lookups: lookups ?? this.lookups,
        hasDestinations: hasDestinations,
        setup: setup,
      );
}

class UsageFilter {
  const UsageFilter({
    this.range = UsageRange.today,
    this.filters = const {},
    this.includeVpnTransport = false,
  });

  final UsageRange range;
  final Map<UsageDimension, String> filters;
  final bool includeVpnTransport;

  UsageFilter copyWith({UsageRange? range, Map<UsageDimension, String>? filters, bool? includeVpnTransport}) =>
      UsageFilter(
        range: range ?? this.range,
        filters: filters ?? this.filters,
        includeVpnTransport: includeVpnTransport ?? this.includeVpnTransport,
      );
}

/// Collects per-app traffic, stores it per minute and serves the dashboard.
class UsageBloc {
  UsageBloc({
    required http.Client Function() httpClient,
    UsageCollector? Function()? collectorFactory,
    Future<Database> Function()? database,
    IpBatchLookup? lookup,
    ReverseLookup? reverse = systemReverseLookup,
  })  : _lookup = lookup ?? geoJsBatchLookup(httpClient),
        _reverse = reverse,
        _collectorFactory = collectorFactory ?? createPlatformCollector,
        _database = database ?? (() => AppDatabase.instance);

  final IpBatchLookup _lookup;
  final ReverseLookup? _reverse;
  final UsageCollector? Function() _collectorFactory;
  final Future<Database> Function() _database;

  UsageStore? _store;
  IpEnricher? _enricher;
  UsageCollector? _collector;
  StreamSubscription<List<FlowDelta>>? _subscription;
  final _pending = <UsageKey, (int, int)>{};
  final _timers = <Timer>[];
  bool _initialized = false;
  bool _syncing = false;

  /// Start of the OS's period in progress at the last [_syncHistory], until
  /// when that sync holds, and the live tracking it was made for.
  DateTime? _liveFrom;
  DateTime? _historyValidUntil;
  DateTime? _historyLiveSince;

  /// How far back the OS's own record is read.
  static const historyDays = 30;

  final _status = BehaviorSubject<UsageStatus>();
  final _view = BehaviorSubject<UsageSummary>();
  final _filter = BehaviorSubject<UsageFilter>.seeded(const UsageFilter());

  /// App icons by the name usage is listed under; null: the OS has none.
  final _icons = <String, Uint8List?>{};
  final _iconsAsked = <String>{};

  /// Changes whenever [appIcon] has new answers.
  final ValueNotifier<int> iconsVersion = ValueNotifier(0);

  /// The app's own icon (PNG), once [requestAppIcons] has fetched it.
  Uint8List? appIcon(String name) => _icons[name];

  /// Fetches the icons of [names] that weren't asked for yet (Android).
  Future<void> requestAppIcons(Iterable<String> names) async {
    final collector = _collector;
    if (collector == null) return;
    final wanted = [
      for (final n in names)
        if (_iconsAsked.add(n)) n,
    ];
    if (wanted.isEmpty) return;
    try {
      final icons = await collector.appIcons(wanted);
      if (icons.isEmpty) return;
      _icons.addAll(icons);
      iconsVersion.value++;
    } catch (e) {
      // Ask again next time the list is shown.
      _iconsAsked.removeAll(wanted);
      debugPrint('App icons unavailable: $e');
    }
  }

  Stream<UsageStatus> get status => _status.stream;
  Stream<UsageSummary> get view => _view.stream;
  Stream<UsageFilter> get filter => _filter.stream;

  bool get _lookups => _enricher?.enabled ?? true;

  void _setStatus(UsageCollectorState state, {String? message, DateTime? since, UsageSetup? setup}) {
    final collector = _collector;
    _status.value = UsageStatus(
      state,
      source: collector?.source,
      message: message,
      since: since,
      lookups: _lookups,
      hasDestinations: collector?.hasDestinations ?? true,
      setup: setup,
    );
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    // Include / Exclude VPN transport, as chosen last time.
    final includeVpnTransport = await AppSharedPreferences.usageIncludeVpnTransport;
    if (includeVpnTransport != _filter.value.includeVpnTransport) {
      _filter.value = _filter.value.copyWith(includeVpnTransport: includeVpnTransport);
    }
    final unsupported = usageUnsupportedReason();
    if (unsupported != null) {
      _setStatus(UsageCollectorState.unsupported, message: unsupported);
      return;
    }
    try {
      final store = UsageStore(await _database());
      final enricher = IpEnricher(
        lookup: _lookup,
        reverse: _reverse,
        onResolved: (details) => store.saveIpDetails(details).catchError((_) {}),
      );
      enricher.preload(await store.loadIpDetails());
      enricher.enabled = await AppSharedPreferences.usageLookups;
      await store.compact(DateTime.now());
      _store = store;
      _enricher = enricher;
    } catch (e) {
      // Lets [setTracking] (the Retry button) try again.
      _initialized = false;
      _setStatus(UsageCollectorState.failed, message: 'Local storage unavailable: $e');
      return;
    }
    _timers
      ..add(Timer.periodic(const Duration(seconds: 15), (_) => flush()))
      ..add(Timer.periodic(const Duration(seconds: 30), (_) {
        if (_subscription != null) _syncHistory();
      }))
      ..add(Timer.periodic(const Duration(seconds: 20), (_) {
        if (_view.hasListener) reload();
      }))
      ..add(Timer.periodic(const Duration(hours: 1), (_) => _store?.compact(DateTime.now())));
    _collector ??= _collectorFactory();
    if (await AppSharedPreferences.usageTracking) {
      await _start();
    } else {
      _setStatus(UsageCollectorState.paused);
    }
    await reload();
  }

  Future<void> _start() async {
    final collector = _collector ??= _collectorFactory();
    if (collector == null || _subscription != null) return;
    UsageSetup? setup;
    try {
      setup = await collector.checkSetup();
    } catch (e) {
      _setStatus(UsageCollectorState.failed, message: '$e');
      return;
    }
    if (setup != null) {
      _setStatus(UsageCollectorState.needsSetup, setup: setup);
      return;
    }
    await _syncHistory(force: true);
    // With the OS's own record there is no "since": it covers the past too.
    _setStatus(UsageCollectorState.running, since: collector.keepsHistory ? null : DateTime.now());
    _subscription = collector.start().listen(
      record,
      onError: (Object e) {
        _subscription = null;
        _setStatus(UsageCollectorState.failed, message: '$e'.replaceFirst('Exception: ', ''));
      },
    );
  }

  /// Where the OS keeps per-app totals itself (Android), makes the stored
  /// usage match them: the last [historyDays] days the first time, afterwards
  /// from where the previous sync left off. That covers the time IRNet was
  /// closed, or paused in the background, which live tracking can't see.
  ///
  /// In between, live tracking carries the period in progress: the record is
  /// read again when that period ends, when live tracking restarted, and
  /// every few minutes ([UsageHistory.validUntil]), or when [force]d.
  Future<void> _syncHistory({bool force = false}) async {
    final store = _store;
    final collector = _collector;
    if (store == null || collector == null || !collector.keepsHistory || _syncing) return;
    final now = DateTime.now();
    final validUntil = _historyValidUntil;
    if (!force && validUntil != null && now.isBefore(validUntil) && collector.liveSince == _historyLiveSince) return;
    _syncing = true;
    try {
      final liveSince = collector.liveSince;
      final oldest = DateTime(now.year, now.month, now.day - (historyDays - 1));
      // Read under another format (other apps or names): start over.
      final sameFormat = await AppSharedPreferences.usageHistoryFormat == collector.historyFormat;
      final saved = sameFormat ? await AppSharedPreferences.usageHistoryFrom : null;
      var from = saved == null ? oldest : DateTime.fromMillisecondsSinceEpoch(saved);
      // Longer ago than the OS remembers, or a clock that was set back.
      if (from.isBefore(oldest) || from.isAfter(now)) from = oldest;
      final history = await collector.history(from: from, until: now);
      await flush();
      // The first time, what earlier versions stored (a one-off import and
      // only the traffic seen while IRNet was open) makes way too.
      await store.applyHistory(history, reset: saved == null);
      // Older usage of apps that only now have a name joins it.
      if (force) await store.renameApps(await collector.betterNames(await store.appNames()));
      _liveFrom = history.liveFrom;
      _historyValidUntil = history.validUntil ?? now;
      _historyLiveSince = liveSince;
      await AppSharedPreferences.setUsageHistoryFrom(history.resumeFrom.millisecondsSinceEpoch);
      if (!sameFormat) await AppSharedPreferences.setUsageHistoryFormat(collector.historyFormat);
    } catch (e) {
      debugPrint('Reading the system\'s usage history failed: $e');
    } finally {
      _syncing = false;
    }
  }

  /// Opens the system screen / prompt that grants what [UsageStatus.setup]
  /// asks for, then checks again.
  Future<void> requestSetup() async {
    await _collector?.requestSetup();
    await _start();
  }

  Future<void> _stop() async {
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
    await _collector?.stop();
    await flush();
  }

  /// Adds collector deltas to the current minute. Public for tests.
  void record(List<FlowDelta> deltas, {DateTime? at}) {
    final minute = minuteStart(at ?? DateTime.now());
    for (final d in deltas) {
      if (d.remoteIp.isEmpty) {
        // Unconnected UDP sockets used for LAN discovery.
        if (localDiscoveryPorts.contains(d.localPort)) continue;
      } else {
        if (isLocalTraffic(classifyIp(d.remoteIp))) continue;
        // A VPN client's own connections outside the tunnel go to its
        // servers: never send those addresses anywhere.
        final vpnTransport = d.iface != InterfaceKind.tunnel && looksLikeVpnApp(d.app);
        if (!vpnTransport) _enricher?.enqueue(d.remoteIp);
      }
      final key = UsageKey(minute, d.app, d.remoteIp, d.iface);
      final current = _pending[key];
      _pending[key] = current == null ? (d.rx, d.tx) : (current.$1 + d.rx, current.$2 + d.tx);
    }
  }

  Future<void> flush() async {
    final store = _store;
    if (store == null || _pending.isEmpty) return;
    final batch = Map.of(_pending);
    _pending.clear();
    try {
      await store.add(batch);
    } catch (e) {
      debugPrint('Saving usage failed: $e');
    }
  }

  Future<void> setTracking(bool enabled) async {
    await AppSharedPreferences.setUsageTracking(enabled);
    if (_store == null) {
      // Storage didn't open: start over, which also starts tracking.
      if (enabled && _status.valueOrNull?.state == UsageCollectorState.failed) await initialize();
      return;
    }
    if (enabled) {
      await _start();
    } else {
      await _stop();
      _setStatus(UsageCollectorState.paused);
    }
  }

  Future<void> setLookups(bool enabled) async {
    await AppSharedPreferences.setUsageLookups(enabled);
    _enricher?.enabled = enabled;
    final s = _status.valueOrNull;
    if (s != null) _status.value = s.copyWith(lookups: enabled);
  }

  void setRange(UsageRange range) => _setFilter(_filter.value.copyWith(range: range));

  /// Narrows the dashboard to one app / domain / country (null clears).
  void setDimensionFilter(UsageDimension dimension, String? key) {
    final filters = Map.of(_filter.value.filters);
    if (key == null || filters[dimension] == key) {
      filters.remove(dimension);
    } else {
      filters[dimension] = key;
    }
    _setFilter(_filter.value.copyWith(filters: filters));
  }

  /// Counts VPN transport in the totals, or not; kept for the next launch.
  void setIncludeVpnTransport(bool include) {
    _setFilter(_filter.value.copyWith(includeVpnTransport: include));
    unawaited(AppSharedPreferences.setUsageIncludeVpnTransport(include));
  }

  void _setFilter(UsageFilter filter) {
    _filter.value = filter;
    reload();
  }

  Future<void> clearHistory() async {
    _pending.clear();
    _enricher?.clear();
    await _store?.clear();
    // Don't bring the cleared days back from the OS's record: only the
    // period in progress follows it again.
    final liveFrom = _liveFrom;
    if (liveFrom != null) await AppSharedPreferences.setUsageHistoryFrom(liveFrom.millisecondsSinceEpoch);
    await reload();
  }

  Future<void> reload() async {
    final store = _store;
    if (store == null) return;
    // The user may have just granted access in system settings.
    if (_status.valueOrNull?.state == UsageCollectorState.needsSetup) await _start();
    await flush();
    final filter = _filter.value;
    final now = DateTime.now();
    final (from, to) = filter.range.bounds(now);
    final summary = UsageSummary(
      range: filter.range,
      from: from,
      to: to,
      records: await store.records(from, to),
      countryNames: await store.countryNames(),
      providerNames: await store.providerNames(),
      filters: filter.filters,
      includeVpnTransport: filter.includeVpnTransport,
    );
    final binSeconds = filter.range == UsageRange.all
        ? pickBinSeconds(to - (await _firstTimestamp(store) ?? to - 86400), maxBins: 60)
        : filter.range.binSeconds;
    summary.binSeconds = binSeconds;
    summary.timeline = await store.timeline(
      from: from,
      to: to,
      binSeconds: binSeconds,
      utcOffset: now.timeZoneOffset,
      filters: filter.filters,
      excludeVpnApps: summary.countsVpnTransport ? const {} : summary.hiddenVpnApps,
    );
    if (!identical(filter, _filter.value)) return;
    _view.value = summary;
  }

  Future<int?> _firstTimestamp(UsageStore store) async {
    final rows = await store.db.rawQuery(
        'SELECT MIN(ts) AS ts FROM (SELECT MIN(ts) AS ts FROM usage_minute UNION ALL SELECT MIN(ts) FROM usage_hour)');
    return (rows.first['ts'] as num?)?.toInt();
  }

  Future<void> dispose() async {
    for (final t in _timers) {
      t.cancel();
    }
    _enricher?.dispose();
    await _stop();
  }
}
