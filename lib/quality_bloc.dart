import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import 'data/app_database.dart';
import 'data/call_quality.dart';
import 'data/quality.dart';
import 'data/quality_report.dart';
import 'data/quality_store.dart';
import 'data/shared_preferences.dart';
import 'utils/call_monitor.dart';
import 'utils/call_tester.dart';
import 'utils/quality_monitor.dart';
import 'utils/quality_probes.dart';
import 'utils/time_utils.dart';

/// What the live part of the quality dashboard shows.
class QualityLive {
  const QualityLive({
    required this.supported,
    required this.running,
    required this.interval,
    required this.recent,
    required this.samples,
    this.server,
    this.startedAt,
    this.udpSkipped = false,
    this.udpUnavailable,
    this.settling = false,
  });

  final bool supported;
  final bool running;
  final Duration interval;

  /// Exit point probes are currently attributed to.
  final ServerInfo? server;
  final DateTime? startedAt;

  /// Stats over [liveWindow] for the current server.
  final QualityStats recent;

  /// Raw probes for the live chart (current server, last [chartWindow]).
  final List<ProbeSample> samples;

  /// UDP isn't measured because a system proxy is set.
  final bool udpSkipped;

  /// UDP probes can't be sent at all (local error); HTTPS takes over.
  final String? udpUnavailable;

  /// Just woke from sleep: results are held until the connection is back.
  final bool settling;

  /// Probing this connection, with too few results so far to grade it.
  bool get measuring => running && !recent.conclusive;

  /// The score to show: null until [recent] has enough probes for a verdict.
  QualityScore? get verdict => recent.verdict;

  static const liveWindow = Duration(minutes: 2);
  static const chartWindow = Duration(minutes: 5);
}

class QualityFilter {
  const QualityFilter({
    this.range = QualityRange.hours24,
    this.grouping = QualityGrouping.server,
    this.selected,
  });

  final QualityRange range;
  final QualityGrouping grouping;

  /// Comparison row whose history is charted; null = everything.
  final String? selected;

  QualityFilter copyWith({QualityRange? range, QualityGrouping? grouping, String? Function()? selected}) =>
      QualityFilter(
        range: range ?? this.range,
        grouping: grouping ?? this.grouping,
        selected: selected == null ? this.selected : selected(),
      );
}

/// History + comparison for the current filter.
class QualityDashboard {
  const QualityDashboard({
    required this.filter,
    required this.rows,
    required this.bins,
    required this.binSeconds,
    required this.from,
    required this.to,
    required this.currentServer,
  });

  final QualityFilter filter;
  final List<ServerQuality> rows;
  final List<QualityBin> bins;
  final int binSeconds;
  final int from;
  final int to;
  final String currentServer;

  ServerQuality? get selectedRow {
    for (final r in rows) {
      if (r.key == filter.selected) return r;
    }
    return null;
  }

  /// Whether [row] contains the server probes currently go to.
  bool isCurrent(ServerQuality row) => row.ips.contains(currentServer);
}

enum CallTestStatus { idle, running, done, failed }

class CallTestState {
  const CallTestState(this.status, {this.progress, this.result, this.error});

  final CallTestStatus status;
  final CallTestProgress? progress;
  final CallTestResult? result;
  final String? error;

  bool get running => status == CallTestStatus.running;
}

/// A finished call test with what is known about its exit server.
class CallTestEntry {
  const CallTestEntry(this.result, this.server);
  final CallTestResult result;
  final ServerInfo? server;
}

/// Runs the quality monitor, persists its minutes and serves dashboard data.
class QualityBloc {
  /// [proxy]: the HTTP proxy IRNet's requests use (the VPN's, or a system
  /// proxy). [udpProxy]: a SOCKS5 proxy that carries UDP the way the other
  /// apps' UDP goes (Android Tunnel mode); without one, UDP isn't measured
  /// while [proxy] is set, since it would bypass the proxy.
  QualityBloc({
    String? Function()? proxy,
    String? Function()? udpProxy,
    VoidCallback? onRecovered,
    QualityMonitor? monitor,
    Future<Database> Function()? database,
    CallTester? callTester,
  })  : _proxy = proxy,
        _udpProxy = udpProxy,
        _database = database ?? (() => AppDatabase.instance),
        _callTester = callTester ?? CallTester(proxy: proxy, udpProxy: udpProxy),
        monitor = monitor ??
            QualityMonitor(
              udp: StunProber(socks: udpProxy),
              http: HttpsProber(proxy: proxy),
              onRecovered: onRecovered,
              skipUdp: () => proxy?.call() != null && udpProxy?.call() == null,
            );

  final String? Function()? _proxy;
  final String? Function()? _udpProxy;
  final Future<Database> Function() _database;
  final CallTester _callTester;
  final QualityMonitor monitor;

  QualityStore? _store;
  ServerInfo? _server;
  Timer? _flushTimer;
  Timer? _reloadTimer;
  bool _initialized = false;

  final _live = BehaviorSubject<QualityLive>();
  final _dashboard = BehaviorSubject<QualityDashboard>();
  final _filter = BehaviorSubject<QualityFilter>.seeded(const QualityFilter());
  final _callTest = BehaviorSubject<CallTestState>.seeded(const CallTestState(CallTestStatus.idle));
  final _callTests = BehaviorSubject<List<CallTestEntry>>.seeded(const []);

  Stream<QualityLive> get live => _live.stream;
  Stream<CallTestState> get callTest => _callTest.stream;

  /// Recent call tests, newest first.
  Stream<List<CallTestEntry>> get callTests => _callTests.stream;
  Stream<QualityDashboard> get dashboard => _dashboard.stream;
  Stream<QualityFilter> get filter => _filter.stream;
  QualityLive? get currentLive => _live.valueOrNull;

  static bool get isSupported => AppDatabase.isSupported;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    if (!isSupported) {
      _emitLive();
      return;
    }
    monitor.interval = Duration(seconds: await AppSharedPreferences.qualityInterval);
    monitor.changes.listen((_) => _emitLive());
    try {
      final store = QualityStore(await _database());
      await store.prune(DateTime.now());
      _store = store;
    } catch (e) {
      debugPrint('Quality history unavailable: $e');
    }
    if (await AppSharedPreferences.qualityMonitoring) monitor.start();
    _flushTimer = Timer.periodic(const Duration(seconds: 10), (_) => flush());
    _reloadTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_dashboard.hasListener) reload();
    });
    _emitLive();
    await _loadCallTests();
    await reload();
  }

  CallMonitor? _callMonitor;

  /// Watches the connection second by second during a real call (Call
  /// quality section); it runs until stopped, whatever is on screen.
  CallMonitor get callMonitor => _callMonitor ??= CallMonitor(tester: _callTester);

  @visibleForTesting
  set callMonitor(CallMonitor value) => _callMonitor = value;

  /// Simulates a call on the current connection (about 15 s and ~4 MB). Not
  /// while the call monitor runs: its download would show up as a dropout.
  Future<void> runCallTest() async {
    if (_callTest.value.running || (_callMonitor?.value.active ?? false)) return;
    _callTest.value = const CallTestState(CallTestStatus.running,
        progress: CallTestProgress(CallTestPhase.voice, 0));
    try {
      final result = await _callTester.run(
        server: monitor.server,
        onProgress: (p) => _callTest.value = CallTestState(CallTestStatus.running, progress: p),
      );
      await _store?.saveCallTest(result);
      _callTest.value = CallTestState(CallTestStatus.done, result: result);
      await _loadCallTests();
    } on ProbeUnavailable catch (e) {
      _callTest.value = CallTestState(CallTestStatus.failed, error: e.message);
    } catch (e) {
      _callTest.value = CallTestState(CallTestStatus.failed, error: 'The call test failed: $e');
    }
  }

  Future<void> _loadCallTests() async {
    final store = _store;
    if (store == null) return;
    final tests = await store.callTests();
    final servers = await store.servers();
    _callTests.value = [for (final t in tests) CallTestEntry(t, servers[t.server])];
  }

  /// Feeds the public-IP lookup result: probes are attributed to this IP.
  void onIpLookup(dynamic json) {
    final info = ServerInfo.fromLookup(json);
    if (info == null) return;
    _server = info;
    monitor.setServer(info.ip);
    _store?.touchServer(info, DateTime.now());
    _emitLive();
  }

  void onNetworkChanged() => monitor.onNetworkChanged();

  /// The system is going to sleep: stop counting and save what we have.
  Future<void> onSleep() async {
    monitor.onSleep();
    await flush();
  }

  /// The system woke up: results wait until the connection is back.
  void onWake() => monitor.onWake();

  Future<void> setEnabled(bool enabled) async {
    await AppSharedPreferences.setQualityMonitoring(enabled);
    if (enabled) {
      monitor.start();
    } else {
      monitor.stop();
      await flush();
    }
    _emitLive();
  }

  Future<void> setIntervalSeconds(int seconds) async {
    await AppSharedPreferences.setQualityInterval(seconds);
    monitor.setInterval(Duration(seconds: seconds));
    _emitLive();
  }

  void setRange(QualityRange range) => _setFilter(_filter.value.copyWith(range: range));

  void setGrouping(QualityGrouping grouping) =>
      _setFilter(_filter.value.copyWith(grouping: grouping, selected: () => null));

  /// Selects a comparison row (tapping the selected one clears it).
  void toggleSelected(String key) {
    final current = _filter.value.selected;
    _setFilter(_filter.value.copyWith(selected: () => current == key ? null : key));
  }

  void _setFilter(QualityFilter filter) {
    _filter.value = filter;
    reload();
  }

  /// Names the server [server] belongs to (every IP of its subnet); [server]
  /// is an exit IP or a server row's key.
  Future<void> rename(String server, String? label) async {
    await _store?.setLabel(server, label);
    await reload();
  }

  Future<void> clearHistory() async {
    monitor.takeDirtyWindows();
    await _store?.clear();
    final server = _server;
    if (server != null) await _store?.touchServer(server, DateTime.now());
    if (!_callTest.value.running) _callTest.value = const CallTestState(CallTestStatus.idle);
    _callTests.value = const [];
    await reload();
  }

  /// Writes finished and in-progress minutes to the database.
  Future<void> flush() async {
    final store = _store;
    final windows = monitor.takeDirtyWindows();
    if (store == null || windows.isEmpty) return;
    try {
      await store.saveWindows(windows);
    } catch (e) {
      debugPrint('Saving quality data failed: $e');
    }
  }

  Future<void> reload() async {
    final store = _store;
    if (store == null) return;
    await flush();
    final filter = _filter.value;
    final now = DateTime.now();
    final to = epochSeconds(now) + 60;
    final span = filter.range.span;
    final first = span == null ? await store.firstTimestamp() : null;
    final from = span == null ? (first ?? to - 3600) : to - span.inSeconds;
    final rows = await store.compare(from: from, to: to, grouping: filter.grouping);
    List<String>? servers;
    for (final r in rows) {
      if (r.key == filter.selected) servers = r.ips;
    }
    final binSeconds = pickBinSeconds(to - from, maxBins: 150);
    final bins = await store.history(
      from: from,
      to: to,
      binSeconds: binSeconds,
      utcOffset: now.timeZoneOffset,
      servers: servers,
    );
    // The filter may have changed while querying; only publish the latest.
    if (!identical(filter, _filter.value)) return;
    _dashboard.value = QualityDashboard(
      filter: filter,
      rows: rows,
      bins: bins,
      binSeconds: binSeconds,
      from: from,
      to: to,
      currentServer: monitor.server,
    );
  }

  /// The dashboard as it is now (range, grouping and selected row) plus the
  /// raw minutes and call tests behind it, for exporting. Null without a
  /// history store.
  Future<QualityReport?> report({String appVersion = '', String platform = ''}) async {
    final store = _store;
    if (store == null) return null;
    await reload();
    final dashboard = _dashboard.valueOrNull;
    if (dashboard == null) return null;
    final servers = await store.servers();
    final server = _server;
    return QualityReport(
      generatedAt: DateTime.now(),
      range: dashboard.filter.range,
      grouping: dashboard.filter.grouping,
      from: dashboard.from,
      to: dashboard.to,
      binSeconds: dashboard.binSeconds,
      rows: dashboard.rows,
      bins: dashboard.bins,
      minutes: await store.minutes(from: dashboard.from, to: dashboard.to),
      servers: servers,
      callTests: await store.callTests(limit: 1000, from: dashboard.from, to: dashboard.to),
      samples: List.of(monitor.samples),
      selected: dashboard.selectedRow,
      current: server == null ? null : (servers[server.ip] ?? server),
      probeInterval: monitor.interval,
      appVersion: appVersion,
      platform: platform,
    );
  }

  void _emitLive() {
    final since = DateTime.now().subtract(QualityLive.chartWindow);
    final wasMeasuring = _live.valueOrNull?.measuring ?? false;
    final live = QualityLive(
      supported: isSupported,
      running: monitor.isRunning,
      interval: monitor.interval,
      server: _server,
      startedAt: monitor.startedAt,
      recent: monitor.recentStats(QualityLive.liveWindow),
      samples: [
        for (final s in monitor.samples)
          if (s.server == monitor.server && !s.time.isBefore(since)) s,
      ],
      udpSkipped: _proxy?.call() != null && _udpProxy?.call() == null,
      udpUnavailable: monitor.udpUnavailable,
      settling: monitor.settling,
    );
    _live.value = live;
    // The verdict is in: the comparison row of this server shows it too.
    if (wasMeasuring && !live.measuring && live.running && _dashboard.hasListener) reload();
  }

  Future<void> dispose() async {
    _flushTimer?.cancel();
    _reloadTimer?.cancel();
    monitor.stop();
    unawaited(_callMonitor?.stop());
    await flush();
  }
}
