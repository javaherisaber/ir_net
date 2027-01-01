import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:rxdart/rxdart.dart';

import 'v2ray/delay_tester.dart';
import 'v2ray/geo_assets.dart';
import 'v2ray/iran_extra_rules.dart';
import 'utils/firebase.dart';
import 'utils/notifier.dart';
import 'v2ray/kill_switch.dart';
import 'v2ray/linux_tunnel_setup.dart';
import 'v2ray/mac_tunnel_helper.dart';
import 'v2ray/models.dart';
import 'v2ray/routing_rules.dart';
import 'v2ray/share/share_controller.dart';
import 'v2ray/share/share_models.dart' show ShareInvite;
import 'v2ray/share_link.dart';
import 'v2ray/subscription.dart';
import 'v2ray/v2ray_store.dart';
import 'v2ray/vpn_engine.dart';
import 'v2ray/windows_tunnel_task.dart';
import 'v2ray/xray_runner.dart';

export 'v2ray/models.dart';

/// Outcome of an import (clipboard, QR code, typed link).
class ImportResult {
  ImportResult({
    this.added = 0,
    this.duplicates = 0,
    this.unsupported = 0,
    this.subscriptions = const [],
    this.errors = const [],
  });

  final int added;
  final int duplicates;
  final int unsupported;

  /// Names of subscriptions added or refreshed, with their config counts.
  final List<({String name, int configs})> subscriptions;
  final List<String> errors;

  bool get isEmpty => added == 0 && subscriptions.isEmpty;

  String get message {
    final parts = <String>[];
    for (final s in subscriptions) {
      parts.add('Added subscription “${s.name}” (${s.configs} config${s.configs == 1 ? '' : 's'})');
    }
    if (added > 0) parts.add('Added $added config${added == 1 ? '' : 's'}');
    if (duplicates > 0) parts.add('$duplicates already in the list');
    if (unsupported > 0) parts.add('$unsupported skipped (only VLESS, VMess, Trojan and WireGuard are supported)');
    if (errors.isNotEmpty) parts.add(errors.first);
    if (parts.isEmpty) return 'No VLESS, VMess, Trojan or WireGuard config or subscription link found';
    return parts.join(' · ');
  }
}

/// V2Ray (Xray) VPN: configs, subscriptions, delay tests, routing rules,
/// geo assets and the connection.
class V2rayBloc {
  V2rayBloc({
    VpnEngine? engine,
    V2rayStore? store,
    this.onConnectionChanged,
    SubscriptionClient? subscriptionClient,
    KillSwitch? Function()? killSwitch,
    Future<void> Function()? waitForNetwork,
    http.Client Function()? httpClient,
    ShareController? share,
    Future<ByteData> Function(String asset)? loadAsset,
  })  : _store = store ?? V2rayStore(),
        _httpClientOverride = httpClient,
        _engineOverride = engine,
        _subscriptionClient = subscriptionClient,
        _killSwitchFactory = killSwitch ?? KillSwitch.forPlatform,
        _waitForNetwork = waitForNetwork ?? _defaultWaitForNetwork,
        _shareOverride = share,
        _loadAsset = loadAsset ?? rootBundle.load;

  final ShareController? _shareOverride;
  ShareController? _share;

  /// VPN sharing: this device's share and joining others' (lib/v2ray/share).
  ShareController get share => _share ??= _shareOverride ??
      ShareController(
        store: _store,
        vpnConnected: () => value.connection.isConnected,
        reconnectVpn: _applySettings,
        entryPort: () => value.connection.sharePort,
        useDefaultHost: value.unsupportedReason == null,
      );
  (bool, int?) _sharedVpn = (false, null);

  final V2rayStore _store;
  final Future<ByteData> Function(String asset) _loadAsset;
  final VpnEngine? _engineOverride;
  final KillSwitch? Function() _killSwitchFactory;
  final Future<void> Function() _waitForNetwork;
  KillSwitch? _killSwitchInstance;
  Map<String, dynamic>? _cutState;
  VpnEngine? _engine;
  SubscriptionClient? _subscriptionClient;

  /// Called after connecting / disconnecting, so the app re-checks its IP.
  final VoidCallback? onConnectionChanged;

  final _state = BehaviorSubject<V2rayState>.seeded(const V2rayState());
  StreamSubscription<EngineEvent>? _engineEvents;
  DelayTester? _tester;
  Timer? _refreshTimer;
  Timer? _healthTimer;
  Timer? _activeTimer;
  Timer? _reconnectTimer;
  Future<void> _queue = Future.value();
  bool _initialized = false;

  /// Health checks that failed in a row.
  int _healthFailures = 0;

  /// The reconnect in progress (see [V2rayConnection.reconnecting]): core
  /// restarts so far, failed checks since the last one, whether the user was
  /// told (so they hear when it's back), whether an attempt is running, and
  /// whether another was asked for meanwhile.
  int _restarts = 0;
  int _silentChecks = 0;
  bool _reconnectAnnounced = false;
  bool _retryRunning = false;
  bool _retryAgain = false;

  /// The core stopped while [_connect] was still bringing it up.
  String? _stoppedWhileConnecting;

  /// The configs of the current Auto connection, in outbound order.
  List<V2rayProfile> _autoProfiles = const [];

  /// The first wait between reconnect attempts; each failure doubles it, up
  /// to [reconnectMaxDelay]. IRNet never stops trying by itself.
  @visibleForTesting
  static Duration reconnectBaseDelay = const Duration(seconds: 2);
  @visibleForTesting
  static Duration reconnectMaxDelay = const Duration(minutes: 1);

  /// [reconnectBaseDelay] doubled [failures] times, at most [reconnectMaxDelay].
  @visibleForTesting
  static Duration reconnectDelay(int failures) {
    var delay = reconnectBaseDelay;
    for (var i = 0; i < failures && delay < reconnectMaxDelay; i++) {
      delay *= 2;
    }
    return delay > reconnectMaxDelay ? reconnectMaxDelay : delay;
  }

  VpnEngine get engine => _engine ??= _engineOverride ?? VpnEngine.forPlatform(_store);

  Stream<V2rayState> get state => _state.stream;
  V2rayState get value => _state.value;

  /// HTTP proxy for IRNet's own requests while connected, else null.
  String? get localProxy => value.connection.isConnected ? value.connection.httpProxy : null;

  /// SOCKS5 proxy for IRNet's UDP probes while connected (Android Tunnel
  /// mode), so they measure the VPN's UDP path.
  String? get udpProxy => value.connection.isConnected ? value.connection.udpProxy : null;

  SubscriptionClient get _subscriptions => _subscriptionClient ??= SubscriptionClient(httpClient: _httpClient);

  final http.Client Function()? _httpClientOverride;

  http.Client _httpClient() {
    if (_httpClientOverride != null) return _httpClientOverride();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final proxy = localProxy;
    if (proxy != null) client.findProxy = (_) => 'PROXY $proxy';
    return IOClient(client);
  }

  void _emit(V2rayState s) {
    if (!_state.isClosed) _state.add(s);
  }

  Future<void> _save() => _store.save(value);

  /// Runs [task] after any connect/disconnect in progress.
  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    final snap = await _store.load();
    _emit(value.copyWith(
      loaded: true,
      profiles: snap.profiles,
      subscriptions: snap.subscriptions,
      selectedId: snap.selectedId,
      delays: snap.delays,
      settings: snap.settings,
      assets: snap.assets,
      unsupportedReason: engine.unsupportedReason,
      defaultMode: engine.defaultMode,
    ));
    _cutState = await _store.loadNetworkCut();
    if (_cutState != null) _emit(value.copyWith(networkCut: true));
    _engineEvents = engine.events.listen(_onEngineEvent);
    // The share core follows the VPN: into it while it's up (desktop
    // switches here; Android's share service follows the VPN itself).
    _state.listen((s) {
      final vpn = (s.connection.isConnected, s.connection.sharePort);
      if (vpn == _sharedVpn) return;
      _sharedVpn = vpn;
      unawaited(share.onVpnChanged());
    });
    try {
      await engine.recover();
    } catch (e) {
      debugPrint('V2Ray: recovery failed: $e');
    }
    if (!kIsWeb && Platform.isAndroid) unawaited(_removePluginGeoCopies());
    unawaited(share.load().catchError((Object e) => debugPrint('V2Ray: share load failed: $e')));
    final iranUpdated = await _store.loadIranRulesUpdated();
    if (iranUpdated != null) _emit(value.copyWith(iranRules: IranRulesStatus(updatedAt: iranUpdated)));
    // The VPN isn't connected at launch: the kill switch keeps the network off.
    unawaited(_serial(_enforceKillSwitch));
    if (value.settings.connectOnLaunch && value.unsupportedReason == null) {
      // After a moment, so an Android VPN that is still running reports in first.
      unawaited(Future.delayed(launchConnectDelay, () {
        if (_state.isClosed) return;
        final c = value.connection;
        if (!c.isOn && !c.isBusy && value.profiles.isNotEmpty) connect();
      }));
    }
    // Refresh stale subscriptions (and the Iran rules, weekly) shortly after
    // launch, then hourly; warn about expiring subscriptions.
    _refreshTimer = Timer.periodic(const Duration(hours: 1), (_) => _hourly());
    unawaited(Future.delayed(const Duration(seconds: 5), _hourly));
  }

  @visibleForTesting
  static Duration launchConnectDelay = const Duration(seconds: 3);

  Future<void> _hourly() async {
    if (_state.isClosed) return;
    await refreshStaleSubscriptions();
    final updated = value.iranRules.updatedAt;
    if (value.settings.iranDirect &&
        (updated == null || DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(updated)).inDays >= 7)) {
      await updateIranRules();
    }
    await checkSubscriptionAlerts();
  }

  Future<void> dispose() async {
    _refreshTimer?.cancel();
    _healthTimer?.cancel();
    _activeTimer?.cancel();
    _reconnectTimer?.cancel();
    _tester?.cancel();
    if (value.connection.phase != ConnectionPhase.disconnected) {
      try {
        await engine.disconnect();
      } catch (_) {}
      _emit(value.copyWith(connection: V2rayConnection.idle));
    }
    // Quitting stops sharing too.
    try {
      await _share?.host?.stop();
    } catch (_) {}
    // Quitting leaves no VPN running, so the kill switch turns the network off.
    await _enforceKillSwitch();
    await _engineEvents?.cancel();
  }

  void _onEngineEvent(EngineEvent event) {
    switch (event) {
      case EngineStopped(:final error, :final revoked, :final lasting):
        final c = value.connection;
        if (c.phase == ConnectionPhase.disconnected || c.phase == ConnectionPhase.disconnecting) return;
        if (c.phase == ConnectionPhase.connecting || c.changing) {
          // The connect in progress fails with it (see [_connect]).
          _stoppedWhileConnecting = error ?? 'The VPN stopped right after starting';
          return;
        }
        // Already down (a failed connect): nothing changes.
        if (!c.isConnected && !c.reconnecting) return;
        _stopWatching();
        // A lasting stop (a shared VPN's hotspot is gone) can't come back by
        // reconnecting: retrying would only bring up Android's search for it.
        if (!revoked && !lasting && value.settings.autoReconnect && c.profileId != null) {
          _coreStopped(c, error);
          return;
        }
        _endReconnecting();
        _emit(value.copyWith(
          connection: V2rayConnection(
            phase: error == null ? ConnectionPhase.disconnected : ConnectionPhase.failed,
            profileId: c.profileId,
            profileName: c.profileName,
            error: error,
          ),
        ));
        onConnectionChanged?.call();
        unawaited(_serial(_enforceKillSwitch));
        final name = c.profileName ?? 'The VPN';
        _notify(
            'VPN disconnected',
            revoked
                ? '$name was turned off outside IRNet (another VPN app, or Android\'s VPN settings).'
                : (error == null ? '$name stopped.' : '$name stopped: $error'),
            id: 'vpn-state');
      case EngineTraffic():
        if (!value.connection.isConnected) return;
        _emit(value.copyWith(
          connection: value.connection.withTraffic(
            uploadSpeed: event.uploadSpeed,
            downloadSpeed: event.downloadSpeed,
            uploaded: event.uploaded,
            downloaded: event.downloaded,
          ),
        ));
      case EngineResumed(:final profileId, :final session):
        _emit(value.copyWith(
          selectedId: profileId,
          connection: V2rayConnection(
            phase: ConnectionPhase.connected,
            profileId: profileId,
            profileName: value.profileById(profileId)?.name,
            since: DateTime.now(),
            httpProxy: session.httpProxy,
            udpProxy: session.udpProxy,
            socksProxy: session.socksProxy,
            systemProxy: session.systemProxy,
            mode: value.mode,
          ),
        ));
        _startWatching();
        _clearVpnAlert();
        onConnectionChanged?.call();
        unawaited(_serial(_enforceKillSwitch));
        unawaited(_checkApplied());
    }
  }

  /// A VPN found running at launch: IRNet may have been closed between saving
  /// a setting and the VPN taking it on.
  Future<void> _checkApplied() async {
    _applied = await _store.loadApplied();
    if (_applied == null) return;
    try {
      await share.load(); // the share entry is part of the settings
    } catch (_) {}
    await _applySettings();
  }

  // ───────────────────────────── health & reconnect ─────────────────────────────

  void _startWatching() {
    _healthFailures = 0;
    _healthTimer?.cancel();
    _healthTimer = Timer.periodic(const Duration(seconds: 60), (_) => checkHealth());
    _activeTimer?.cancel();
    if (_autoProfiles.length > 1) {
      _activeTimer = Timer.periodic(const Duration(seconds: 4), (_) => refreshActive());
    }
  }

  void _stopWatching() {
    _healthTimer?.cancel();
    _activeTimer?.cancel();
  }

  /// In Auto: which config the core is on right now (where it says).
  @visibleForTesting
  void refreshActive() {
    final c = value.connection;
    if (!c.isConnected) return;
    final tag = engine.activeOutboundTag;
    final index = tag == null ? null : int.tryParse(tag.substring('proxy-'.length));
    final id = index != null && index < _autoProfiles.length ? _autoProfiles[index].id : null;
    if (id != null && id != c.activeProfileId) _emit(value.copyWith(connection: c.withActive(id)));
  }

  /// A request through the VPN; two failures in a row start reconnecting.
  Future<void> checkHealth() async {
    final c = value.connection;
    if (!c.isConnected || c.reconnecting || c.changing || !value.settings.autoReconnect) return;
    if (await engine.probe()) {
      _healthFailures = 0;
      return;
    }
    final now = value.connection;
    // Changed meanwhile: that was about the connection before.
    if (now.changing || now.since != c.since) return;
    if (!now.isConnected || now.reconnecting || ++_healthFailures < 2) return;
    _healthFailures = 0;
    _startReconnecting(now, notice: 'VPN not responding', error: 'The VPN isn\'t answering');
  }

  // ───────────────────────────── reconnecting ─────────────────────────────
  //
  // Until it works again or the user connects, disconnects or picks another
  // config, the VPN stays on:
  //  - a core that runs but doesn't answer (a bad line) keeps running, so
  //    traffic stays in the tunnel; IRNet only checks again, with backoff
  //    (Xray follows network and route changes by itself), unless the server
  //    answers outside the tunnel: then it connects again beside the old one;
  //  - a core that stopped is started again at once, then with backoff;
  //  - the kill switch counts it as on, so it never cuts the network that
  //    the next attempt needs.

  /// Starts reconnecting [c] (still connected when it only stopped
  /// answering). [notice]: the notification title, or quiet (after sleep).
  void _startReconnecting(V2rayConnection c, {String? notice, String? error}) {
    _stopWatching();
    _endReconnecting();
    _reconnectAnnounced = notice != null;
    if (notice != null) _notify(notice, 'Reconnecting to ${c.profileName ?? 'the server'}…', id: 'vpn-state');
    _emit(value.copyWith(connection: c.withReconnecting(true, error: error)));
    _scheduleRetry(c.isConnected ? reconnectDelay(0) : Duration.zero);
  }

  /// The core stopped by itself: start it again right away, since traffic
  /// has no tunnel meanwhile, and back off if it keeps stopping.
  void _coreStopped(V2rayConnection c, String? error) {
    if (!c.reconnecting) {
      _endReconnecting();
      _reconnectAnnounced = true;
      _notify('VPN disconnected', 'Reconnecting to ${c.profileName ?? 'the VPN'}…', id: 'vpn-state');
    }
    _emit(value.copyWith(
      connection: V2rayConnection(
        phase: ConnectionPhase.failed,
        profileId: c.profileId,
        profileName: c.profileName,
        mode: c.mode,
        error: error ?? 'The VPN stopped',
        reconnecting: true,
      ),
    ));
    onConnectionChanged?.call();
    _scheduleRetry(_restarts == 0 ? Duration.zero : reconnectDelay(_restarts - 1));
  }

  void _scheduleRetry(Duration delay) {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () => unawaited(_retry()));
  }

  /// One reconnect attempt: starts the core if it's down, then checks that
  /// the VPN answers; schedules the next one if not.
  Future<void> _retry() async {
    if (_retryRunning) {
      // Asked again mid-attempt: the core stopped while this attempt's
      // check waited, say (a stopped core answers nothing until the check
      // times out). Go again once this attempt is over.
      _retryAgain = true;
      return;
    }
    _retryRunning = true;
    _retryAgain = false;
    try {
      var c = value.connection;
      if (!c.reconnecting || c.isBusy) return;
      if (!c.isConnected) {
        _restarts++;
        _silentChecks = 0;
        await _connect(c.profileId, auto: true);
        c = value.connection;
        if (!c.reconnecting) return; // the user took over
        if (!c.isConnected) {
          if (_restarts == 3 && !_reconnectAnnounced) {
            _reconnectAnnounced = true;
            _notify('VPN not reconnected',
                'Still trying to reconnect to ${c.profileName ?? 'the VPN'}: ${c.error ?? 'unknown error'}',
                id: 'vpn-state');
          }
          _scheduleRetry(reconnectDelay(_restarts - 1));
          return;
        }
      }
      if (await engine.probe()) {
        _reconnected();
        return;
      }
      c = value.connection;
      // The user took over, or the core stopped meanwhile (see below).
      if (!c.reconnecting || !c.isConnected) return;
      // The server answers outside the VPN, so it isn't the line: connect again,
      // the old connection stays until the new one is up.
      final again = await engine.reconnectHelps();
      c = value.connection;
      if (!c.reconnecting || !c.isConnected || c.isBusy) return;
      if (again) {
        await _connect(c.profileId, auto: true);
        c = value.connection;
        if (!c.reconnecting || !c.isConnected) return;
        if (await engine.probe()) {
          _reconnected();
          return;
        }
        c = value.connection;
        if (!c.reconnecting || !c.isConnected) return;
      }
      _scheduleRetry(reconnectDelay(_silentChecks++));
    } finally {
      _retryRunning = false;
      if (_retryAgain) {
        _retryAgain = false;
        if (!(_reconnectTimer?.isActive ?? false)) _scheduleRetry(Duration.zero);
      }
    }
  }

  /// The VPN answers again.
  void _reconnected() {
    final c = value.connection;
    if (!c.reconnecting || !c.isConnected) return;
    final announced = _reconnectAnnounced;
    _endReconnecting();
    _emit(value.copyWith(connection: c.withReconnecting(false)));
    _startWatching();
    if (AppNotifier.canCancel) {
      _clearVpnAlert();
    } else if (announced) {
      _notify('VPN reconnected', 'Connected to ${c.profileName ?? 'the VPN'}.', id: 'vpn-state');
    }
  }

  /// The VPN is back: takes the alert about its drop away (Android), however
  /// it came back. The alert may be from before IRNet was last closed, or
  /// from before notifications were turned off.
  void _clearVpnAlert() => unawaited(AppNotifier.cancel('vpn-state'));

  /// Forgets the reconnect in progress (it ended, or the user took over).
  void _endReconnecting() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _restarts = 0;
    _silentChecks = 0;
    _reconnectAnnounced = false;
    _retryAgain = false;
  }

  // ───────────────────────────── stop on sleep ─────────────────────────────

  /// The connection "Stop on sleep" took down, to bring back on wake.
  String? _sleepResumeId;

  /// The computer is going to sleep ("Stop on sleep" on): disconnect, and
  /// remember to reconnect on wake. Not a drop, so no notification.
  Future<void> stopForSleep() async {
    final c = value.connection;
    if (!c.isOn) return;
    _sleepResumeId = c.profileId;
    await disconnect();
  }

  /// Woke up: bring back what [stopForSleep] stopped, quietly, and keep
  /// trying until it works, unless the user connected meanwhile.
  Future<void> resumeAfterSleep() async {
    final id = _sleepResumeId;
    _sleepResumeId = null;
    if (id == null) return;
    // With the kill switch's network cut, connecting turns it back on itself.
    if (!value.networkCut) await _waitForNetwork();
    final c = value.connection;
    if (c.isOn || c.isBusy) return;
    _stopWatching();
    _endReconnecting();
    _emit(value.copyWith(
      connection: V2rayConnection(
        phase: ConnectionPhase.failed,
        profileId: id,
        profileName: _nameOf(id),
        mode: value.mode,
        reconnecting: true,
      ),
    ));
    await _retry();
  }

  /// After sleep or a network change: check the connection soon. A
  /// reconnect in progress tries again now instead of at its next step.
  void onNetworkChanged() {
    final c = value.connection;
    if (c.reconnecting) {
      _scheduleRetry(const Duration(seconds: 3));
      return;
    }
    if (!c.isConnected) return;
    _healthFailures = 1;
    Future.delayed(const Duration(seconds: 5), checkHealth);
  }

  String? _nameOf(String id) {
    final group = AutoSelect.groupOf(id);
    return group != null ? autoName(group) : value.profileById(id)?.name;
  }

  void _notify(String title, String body, {String? id}) {
    if (value.settings.notify) unawaited(AppNotifier.show(title, body, id: id));
  }

  /// Warns (at most once a day each) when a subscription is about to expire,
  /// has expired, or is low on data.
  Future<void> checkSubscriptionAlerts() async {
    if (!value.settings.notify) return;
    final now = DateTime.now();
    final today = '${now.year}-${now.month}-${now.day}';
    final sent = await _store.loadNotified();
    var changed = false;
    void once(String key, String title, String body) {
      if (sent[key] == today) return;
      sent[key] = today;
      changed = true;
      _notify(title, body, id: key);
    }

    for (final sub in value.subscriptions) {
      final u = sub.usage;
      if (u == null) continue;
      final left = u.timeLeft(now);
      if (u.isExpired(now)) {
        once('expired:${sub.id}', 'Subscription expired', '${sub.title} has expired. Renew it to keep using its servers.');
      } else if (left != null && left.inHours < 72) {
        final days = left.inHours < 24 ? 'less than a day' : '${(left.inHours / 24).ceil()} days';
        once('expiring:${sub.id}', 'Subscription expiring', '${sub.title} expires in $days.');
      }
      if (!u.isUnlimited && (u.remaining < 1024 * 1024 * 1024 || u.remainingFraction < 0.1)) {
        once('lowdata:${sub.id}', 'Subscription data low', 'Only ${_bytes(u.remaining)} left on ${sub.title}.');
      }
    }
    if (changed) await _store.saveNotified(sent);
  }

  static String _bytes(int b) {
    const gb = 1024 * 1024 * 1024;
    return b >= gb ? '${(b / gb).toStringAsFixed(1)} GB' : '${(b / (1024 * 1024)).toStringAsFixed(0)} MB';
  }

  // ───────────────────────────── import ─────────────────────────────

  /// Share links, base64 blobs, WireGuard configs ([Interface]/[Peer] text),
  /// subscription URLs and import deep links (hiddify://import/…,
  /// v2box://install-sub?url=…, happ://add/…). [nameHint] names a WireGuard
  /// config that has none (its .conf file's name).
  Future<ImportResult> importText(String text, {String? nameHint}) async {
    final subscriptionUrls = <({String url, String? name})>[];
    final rest = <String>[];
    for (final raw in text.split(RegExp(r'[\r\n]+'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final sub = subscriptionLinkOf(line);
      if (sub != null) {
        subscriptionUrls.add(sub);
      } else {
        rest.add(line);
      }
    }

    var added = 0, duplicates = 0, unsupported = 0;
    final errors = <String>[];
    if (rest.isNotEmpty) {
      final parsed = ShareLinkParser.parseText(rest.join('\n'), nameHint: nameHint);
      unsupported = parsed.unsupported;
      errors.addAll(parsed.errors);
      final known = value.profiles.map((p) => p.id).toSet();
      final fresh = <V2rayProfile>[];
      for (final p in parsed.profiles) {
        if (known.contains(p.id)) {
          duplicates++;
        } else {
          fresh.add(p);
          known.add(p.id);
        }
      }
      if (fresh.isNotEmpty) {
        added = fresh.length;
        _emit(value.copyWith(
          profiles: [...value.profiles, ...fresh],
          selectedId: value.selectedId ?? fresh.firstWhere((p) => p.isUsable, orElse: () => fresh.first).id,
        ));
        await _save();
      }
    }

    final subs = <({String name, int configs})>[];
    for (final s in subscriptionUrls) {
      try {
        final sub = await addSubscription(s.url, name: s.name);
        subs.add((name: sub.title, configs: value.profilesOf(sub.id).length));
      } on SubscriptionException catch (e) {
        errors.add(e.message);
      }
    }
    return ImportResult(
      added: added,
      duplicates: duplicates,
      unsupported: unsupported,
      subscriptions: subs,
      errors: errors,
    );
  }

  /// The subscription URL (and optional name) in [line], when it is one:
  /// a plain http(s) URL or another client's import deep link.
  static ({String url, String? name})? subscriptionLinkOf(String line) {
    final lower = line.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return Uri.tryParse(line)?.host.isNotEmpty == true ? (url: line, name: null) : null;
    }
    if (ShareLinkParser.isShareLink(line) || !line.contains('://')) return null;
    final uri = Uri.tryParse(line);
    // ?url=… (v2box/v2rayng/clash/sing-box/hiddify install-config / install-sub)
    final query = uri?.queryParameters;
    final fromQuery = query?['url'];
    if (fromQuery != null && fromQuery.startsWith('http')) {
      final name = query?['name'] ?? (uri!.fragment.isEmpty ? null : uri.fragment);
      return (url: fromQuery, name: name);
    }
    // hiddify://import/<url>#name, happ://add/<url>
    final start = lower.indexOf('http', lower.indexOf('://') + 3);
    if (start < 0) return null;
    var url = line.substring(start);
    String? name;
    final hash = url.indexOf('#');
    if (hash >= 0) {
      name = Uri.decodeComponent(url.substring(hash + 1).split('?').first);
      url = url.substring(0, hash);
    }
    if (!url.contains('://')) {
      try {
        url = Uri.decodeComponent(url);
      } catch (_) {}
    }
    return Uri.tryParse(url)?.host.isNotEmpty == true ? (url: url, name: name?.isEmpty == true ? null : name) : null;
  }

  // ───────────────────────────── subscriptions ─────────────────────────────

  /// Adds (or, for a URL already added, refreshes) a subscription.
  Future<V2raySubscription> addSubscription(String url, {String? name}) async {
    final existing = value.subscriptions.where((s) => s.url == url.trim()).firstOrNull;
    if (existing != null) {
      await updateSubscription(existing.id, rethrowErrors: true);
      return value.subscriptionById(existing.id)!;
    }
    final id = sha1.convert(utf8.encode(url.trim())).toString().substring(0, 12);
    final result = await _subscriptions.fetch(url, subscriptionId: id);
    final sub = V2raySubscription(
      id: id,
      url: url.trim(),
      name: result.meta.title ?? SubscriptionClient.fallbackName(url),
      customName: name,
      usage: result.meta.usage,
      updateIntervalHours: result.meta.updateIntervalHours,
      lastUpdated: DateTime.now().millisecondsSinceEpoch,
      supportUrl: result.meta.supportUrl,
      webPageUrl: result.meta.webPageUrl,
      announce: result.meta.announce,
    );
    final profiles = result.links.profiles;
    _emit(value.copyWith(
      subscriptions: [...value.subscriptions, sub],
      profiles: [...value.profiles, ...profiles],
      selectedId: value.selectedId ??
          profiles.where((p) => p.isUsable).map((p) => p.id).firstOrNull,
    ));
    await _save();
    return sub;
  }

  Future<void> updateSubscription(String id, {bool rethrowErrors = false}) async {
    final sub = value.subscriptionById(id);
    if (sub == null || value.updating.contains(id)) return;
    _emit(value.copyWith(updating: {...value.updating, id}));
    try {
      final result = await _subscriptions.fetch(sub.url, subscriptionId: id);
      final current = value.subscriptionById(id);
      if (current == null) return; // removed meanwhile
      final fresh = result.links.profiles;
      final freshIds = fresh.map((p) => p.id).toSet();
      final others = value.profiles.where((p) => p.subscriptionId != id).toList();
      final delays = Map.of(value.delays)
        ..removeWhere((k, _) => value.profileById(k)?.subscriptionId == id && !freshIds.contains(k));
      _emit(value.copyWith(
        profiles: [...others, ...fresh],
        delays: delays,
        subscriptions: [
          for (final s in value.subscriptions)
            if (s.id == id)
              s.copyWith(
                name: result.meta.title ?? s.name,
                usage: result.meta.usage,
                clearUsage: result.meta.usage == null,
                updateIntervalHours: result.meta.updateIntervalHours,
                lastUpdated: DateTime.now().millisecondsSinceEpoch,
                clearError: true,
                supportUrl: result.meta.supportUrl,
                webPageUrl: result.meta.webPageUrl,
                announce: result.meta.announce,
              )
            else
              s,
        ],
      ));
    } on SubscriptionException catch (e) {
      _emit(value.copyWith(subscriptions: [
        for (final s in value.subscriptions) s.id == id ? s.copyWith(lastError: e.message) : s,
      ]));
      if (rethrowErrors) rethrow;
    } finally {
      _emit(value.copyWith(updating: value.updating.difference({id})));
      await _save();
    }
  }

  Future<void> updateAllSubscriptions() async {
    await Future.wait(value.subscriptions.map((s) => updateSubscription(s.id)));
  }

  Future<void> refreshStaleSubscriptions() async {
    final now = DateTime.now();
    for (final s in value.subscriptions.where((s) => s.isStale(now)).toList()) {
      await updateSubscription(s.id);
    }
  }

  Future<void> renameSubscription(String id, String name) async {
    _emit(value.copyWith(subscriptions: [
      for (final s in value.subscriptions)
        if (s.id == id)
          name.trim().isEmpty ? s.copyWith(clearCustomName: true) : s.copyWith(customName: name.trim())
        else
          s,
    ]));
    await _save();
  }

  Future<void> removeSubscription(String id) async {
    final removed = value.profilesOf(id).map((p) => p.id).toSet();
    _emit(value.copyWith(
      subscriptions: value.subscriptions.where((s) => s.id != id).toList(),
      profiles: value.profiles.where((p) => p.subscriptionId != id).toList(),
      delays: Map.of(value.delays)..removeWhere((k, _) => removed.contains(k)),
      clearSelected: removed.contains(value.selectedId) || value.selectedId == AutoSelect.idFor(id),
    ));
    await _save();
    await _store.forgetQuickConnect(removed);
  }

  Future<void> removeProfile(String id) async {
    _emit(value.copyWith(
      profiles: value.profiles.where((p) => p.id != id).toList(),
      delays: Map.of(value.delays)..remove(id),
      clearSelected: value.selectedId == id,
    ));
    await _save();
    await _store.forgetQuickConnect({id});
  }

  // ───────────────────────────── delay tests ─────────────────────────────

  Future<void> testProfiles(List<V2rayProfile> profiles, {bool all = false}) async {
    if (profiles.isEmpty) return;
    if (value.testingAll && all) return;
    final ids = profiles.map((p) => p.id).toSet();
    _emit(value.copyWith(testing: {...value.testing, ...ids}, testingAll: all || value.testingAll));
    final tester = DelayTester(runner: engine.testRunner, bindInterface: await engine.currentTestInterface());
    if (all) _tester = tester;
    try {
      await tester.run(profiles, (id, result) {
        _emit(value.copyWith(
          delays: {...value.delays, id: result},
          testing: value.testing.difference({id}),
        ));
      });
    } finally {
      _emit(value.copyWith(
        testing: value.testing.difference(ids),
        testingAll: all ? false : value.testingAll,
      ));
      if (all) _tester = null;
      await _save();
    }
  }

  Future<void> testProfile(String id) async {
    final p = value.profileById(id);
    if (p != null && !value.testing.contains(id)) await testProfiles([p]);
  }

  /// Tests every config, or those of one group ([groupId]: a subscription
  /// id, or [manualGroup] for configs added on their own).
  Future<void> testAll({String? groupId}) {
    final profiles = groupId == null
        ? value.profiles
        : value.profiles.where((p) => (p.subscriptionId ?? manualGroup) == groupId).toList();
    return testProfiles(profiles, all: true);
  }

  void cancelTests() => _tester?.cancel();

  static const manualGroup = '_manual';

  /// The lowest successful delay among [profiles] (or all), if any was tested.
  V2rayProfile? fastest([Iterable<V2rayProfile>? profiles]) {
    V2rayProfile? best;
    int? bestMs;
    for (final p in profiles ?? value.profiles) {
      final ms = value.delays[p.id]?.ms;
      if (!p.isUsable || ms == null) continue;
      if (bestMs == null || ms < bestMs) {
        best = p;
        bestMs = ms;
      }
    }
    return best;
  }

  // ───────────────────────────── connection ─────────────────────────────

  Future<void> select(String id) async {
    if (!AutoSelect.isAuto(id) && value.profileById(id) == null) return;
    final c = value.connection;
    _emit(value.copyWith(selectedId: id));
    await _save();
    if (c.isOn && (c.changingTo ?? c.profileId) != id) {
      await connect(id);
    }
  }

  /// Off while it's on, reconnecting included; on otherwise.
  Future<void> toggle() => value.connection.isOn ? disconnect() : connect();

  /// The configs of a group's Auto entry: usable ones, fastest first
  /// (untested next, failed last), at most [AutoSelect.maxServers].
  List<V2rayProfile> autoCandidates(String groupId) {
    int rank(V2rayProfile p) {
      final r = value.delays[p.id];
      if (r == null) return 1 << 28;
      return r.ms ?? (1 << 29);
    }

    final list = value.profiles
        .where((p) => p.isUsable && (p.subscriptionId ?? manualGroup) == groupId)
        .toList()
      ..sort((a, b) => rank(a).compareTo(rank(b)));
    return list.take(AutoSelect.maxServers).toList();
  }

  /// "Auto · Fast VPN" for an Auto id.
  String autoName(String groupId) =>
      'Auto · ${groupId == manualGroup ? 'My configs' : (value.subscriptionById(groupId)?.title ?? 'Subscription')}';

  Future<void> connect([String? id]) {
    engine.cancelConnect(); // one in progress, which this replaces
    return _connect(id);
  }

  /// [auto]: a reconnect attempt (see [_retry]), which keeps the connection
  /// marked as reconnecting; a connect by the user ends the reconnect.
  Future<void> _connect(String? id, {bool auto = false}) => _serial(() => _connectNow(id, auto: auto));

  /// A VPN that's on stays on while it changes over: it is never reported as
  /// down, so nothing that follows it (the share core, the kill switch,
  /// IRNet's own requests) goes around it, and when the change doesn't work
  /// out it goes on as it was.
  Future<void> _connectNow(String? id, {bool auto = false}) async {
    if (!auto) {
      _endReconnecting();
    } else if (!value.connection.reconnecting) {
      return; // the user disconnected or connected meanwhile
    }
    final before = value.connection.isConnected ? value.connection : null;
    // Still reconnecting (turning auto-reconnect off ends it mid-attempt).
    bool still() => auto && value.connection.reconnecting;
    final wanted = id ?? value.selectedId;
    final String targetId;
    final String targetName;
    final List<V2rayProfile> profiles;
    final group = AutoSelect.groupOf(wanted);

    /// Nothing to connect to: a VPN that's on isn't touched.
    void unusable(String? id, String? name, String error) {
      if (before != null) {
        _keep(before, id, name, error);
      } else {
        _fail(id, name, error, gaveUp: auto);
      }
    }

    if (group != null) {
      targetId = wanted!;
      targetName = autoName(group);
      profiles = autoCandidates(group);
      if (profiles.isEmpty) {
        unusable(targetId, targetName, 'No usable configs in this group to choose from');
        return;
      }
    } else {
      final target = value.profileById(wanted) ?? fastest() ?? value.profiles.where((p) => p.isUsable).firstOrNull;
      if (target == null) {
        unusable(null, null, 'Add a config first');
        return;
      }
      if (!target.isUsable) {
        unusable(target.id, target.name, target.problem!);
        return;
      }
      targetId = target.id;
      targetName = target.name;
      profiles = [target];
    }
    if (value.unsupportedReason != null) {
      unusable(targetId, targetName, value.unsupportedReason!);
      return;
    }
    final mode = value.mode;
    _stopWatching();
    _emit(value.copyWith(
      selectedId: targetId,
      // (A change by the user ends a reconnect; one that is the reconnect doesn't.)
      connection: (still() ? before?.withChange(targetId).withReconnecting(true) : before?.withChange(targetId)) ??
          V2rayConnection(
              phase: ConnectionPhase.connecting,
              profileId: targetId,
              profileName: targetName,
              mode: mode,
              reconnecting: still()),
    ));
    unawaited(_save());
    try {
      // First, as it needs no network: once the kill switch lets that back on,
      // every app is outside the VPN until it's up.
      if (value.settings.iranExtra) await _refreshExtraFiles();
      // The kill switch has the network off: bring it back just to connect.
      if (value.networkCut) {
        await engine.prepare(mode);
        await _restoreNetwork();
        if (value.networkCut) throw VpnException(value.killSwitchError ?? 'The network is still off');
        await _waitForNetwork();
      }
      _stoppedWhileConnecting = null;
      // A shared VPN's sharing device may have a new address by now.
      final targets = [for (final p in profiles) p.share == null ? p : await share.resolve(p)];
      // Read in one go: whatever changes after this is applied once this is
      // done (see [_applySettings]).
      final s = value.settings;
      final applied = _settingsKey(mode);
      final session = await engine.connect(
        targets,
        ConnectOptions(
          mode: mode,
          bypassLan: s.bypassLan,
          rules: compiledRules,
          fragment: s.fragment ? s.fragmentOptions : null,
          bypassApps: s.appLists.skip,
          onlyApps: s.appLists.only,
          shareEntry: share.entry,
          savedServers: [for (final p in value.profiles) p.address],
        ),
      );
      final stopped = _stoppedWhileConnecting;
      if (stopped != null) throw VpnException(stopped);
      _autoProfiles = profiles.length > 1 ? profiles : const [];
      _applied = applied;
      unawaited(_store.saveApplied(applied));
      _emit(value.copyWith(
        connection: V2rayConnection(
          phase: ConnectionPhase.connected,
          profileId: targetId,
          profileName: targetName,
          since: DateTime.now(),
          httpProxy: session.httpProxy,
          socksProxy: session.socksProxy,
          udpProxy: session.udpProxy,
          sharePort: session.sharePort,
          systemProxy: session.systemProxy,
          note: session.note,
          mode: mode,
          reconnecting: still(),
        ),
      ));
      _startWatching();
      // A reconnect isn't over until the VPN answers (see [_reconnected]).
      if (!still()) _clearVpnAlert();
      _logConnect(mode, auto: group != null, reconnect: auto, ok: true);
      unawaited(engine.lookUpAhead(value.profiles).catchError((_) {}));
    } on VpnCancelled {
      // Disconnect, or another Connect, ended it while it waited for a
      // shared VPN's hotspot (the VPN before is off by then: a change to such
      // a VPN stops it). That one is queued next and takes over from here: no
      // failure, and no drop to bring back. Not idle, so a Disconnect still
      // stops what the engine started, and not connected, so a Connect
      // doesn't take it for a change.
      _emit(value.copyWith(
        connection: V2rayConnection(phase: ConnectionPhase.connecting, profileId: targetId, profileName: targetName),
      ));
    } catch (e) {
      final error = e is VpnException ? e.message : e.toString();
      // A reconnect can't fix it (a shared VPN's hotspot can't be joined).
      final lasting = e is VpnException && e.lasting;
      if (before != null && still() && e is VpnChangeFailed && _stoppedWhileConnecting == null) {
        // [_retry] goes on with the connection as it was.
        _emit(value.copyWith(
            connection: value.connection.withChangeFailed(
                '${before.profileName ?? 'The VPN'} isn\'t answering, and connecting again didn\'t work: $error')));
      } else if (before != null && e is VpnChangeFailed && _stoppedWhileConnecting == null) {
        _keep(before, targetId, targetName, error);
      } else if (before != null && e is! VpnRevoked && !lasting && value.settings.autoReconnect) {
        // It was on, and the change took it down: bring it back, as after
        // any other drop, rather than leave everything outside it.
        _coreStopped(V2rayConnection(
            phase: ConnectionPhase.failed, profileId: targetId, profileName: targetName, mode: mode), error);
      } else {
        _fail(targetId, targetName, error,
            reconnecting: still() && !lasting, gaveUp: auto && lasting, mode: mode);
      }
      // A reconnect that keeps failing tries every minute: count it once.
      if (!auto || _restarts <= 1) _logConnect(mode, auto: group != null, reconnect: auto, ok: false);
    }
    onConnectionChanged?.call();
    await _enforceKillSwitch();
  }

  /// [before] goes on as it was: it couldn't change to [name] (another
  /// server), or to new settings when [id] is its own.
  void _keep(V2rayConnection before, String? id, String? name, String error) {
    final own = before.profileName ?? 'the VPN';
    final text = id == before.profileId
        ? 'The change isn\'t in use yet, the VPN runs on with the settings from before: $error'
        : 'Couldn\'t switch${name == null ? '' : ' to $name'}, still connected to $own: $error';
    // With what it reported since.
    final now = value.connection.isConnected ? value.connection : before;
    _emit(value.copyWith(
      selectedId: before.profileId,
      connection: now.withChangeFailed(before.reconnecting
          ? '$text\n$own isn\'t answering. If it doesn\'t come back, disconnect and connect again.'
          : text),
    ));
    if (before.reconnecting) {
      _startReconnecting(value.connection, error: before.error);
    } else {
      _startWatching();
    }
  }

  /// Analytics (Android only): how and whether it connected, never which
  /// server. [reconnect]: the automatic reconnect after the VPN dropped.
  void _logConnect(VpnMode mode, {required bool auto, required bool reconnect, required bool ok}) =>
      Analytics.event('vpn_connect', {
        'mode': mode.name,
        'server': auto ? 'auto' : 'single',
        'reconnect': reconnect ? 1 : 0,
        'result': ok ? 'ok' : 'failed',
      });

  /// [reconnecting]: an attempt that failed, with more to come. [gaveUp]: a
  /// reconnect that can't go on (no config to connect to), so it ends here
  /// and says so.
  void _fail(String? id, String? name, String error, {bool reconnecting = false, bool gaveUp = false, VpnMode? mode}) {
    final wasReconnecting = value.connection.reconnecting;
    _emit(value.copyWith(
      connection: V2rayConnection(
        phase: ConnectionPhase.failed,
        profileId: id,
        profileName: name,
        error: error,
        mode: mode,
        reconnecting: reconnecting,
      ),
    ));
    if (gaveUp && wasReconnecting) {
      _endReconnecting();
      _notify('VPN not reconnected', 'IRNet stopped trying to reconnect: $error', id: 'vpn-state');
    }
  }

  Future<void> disconnect() {
    engine.cancelConnect(); // or this would wait for it
    return _serial(_disconnect);
  }

  Future<void> _disconnect() async {
    _endReconnecting();
    _stopWatching();
    if (value.connection.phase == ConnectionPhase.disconnected) return;
    final c = value.connection;
    _emit(value.copyWith(
      connection: V2rayConnection(
          phase: ConnectionPhase.disconnecting, profileId: c.profileId, profileName: c.profileName),
    ));
    try {
      await engine.disconnect();
    } catch (e) {
      debugPrint('V2Ray: disconnect failed: $e');
    }
    final since = c.since;
    if (c.isConnected) {
      Analytics.event('vpn_disconnect', {
        if (c.mode != null) 'mode': c.mode!.name,
        if (since != null) 'minutes': DateTime.now().difference(since).inMinutes,
      });
    }
    _emit(value.copyWith(connection: V2rayConnection.idle));
    onConnectionChanged?.call();
    await _enforceKillSwitch();
  }

  /// What the VPN was last connected with (see [_settingsKey]).
  String? _applied;

  /// Everything in the settings a connection is made from, as a fingerprint
  /// (the share entry has a password). [mode]: the one it's made in, which
  /// the settings may no longer have by then.
  String _settingsKey([VpnMode? mode]) {
    final s = value.settings;
    final entry = share.entry;
    final parts = [
      (mode ?? value.mode).name,
      s.bypassLan,
      s.rules,
      s.iranDirect,
      if (s.iranExtra) 'iranExtra',
      s.fragment ? s.fragmentOptions.toJson() : null,
      s.appLists.skip,
      s.appLists.only,
      entry == null ? null : [entry.port, entry.user, entry.pass],
      [for (final a in value.assets) [a.fileName, a.importedAt]],
    ];
    return sha256.convert(utf8.encode(jsonEncode(parts))).toString();
  }

  /// Gives the VPN the settings as they are now, when it's on and runs with
  /// others. In turn after whatever is under way: a change made while the
  /// VPN connects, or while it takes on another one, isn't lost, and several
  /// made at once are applied together.
  Future<void> _applySettings() => _serial(() async {
        final c = value.connection;
        if (c.isConnected && _applied == _settingsKey()) return;
        // The Quick Settings tile would bring back the settings from before.
        await _store.forgetQuickConnect();
        if (c.isConnected && c.profileId != null) await _connectNow(c.profileId);
      });

  // ───────────────────────────── mode & kill switch ─────────────────────────────

  Future<void> setMode(VpnMode mode) async {
    if (mode == value.mode && value.settings.mode != null) return;
    _emit(value.copyWith(settings: value.settings.copyWith(mode: mode)));
    await _save();
    await _applySettings();
  }

  /// Tunnel mode's one-time setup is in place on this computer, so it
  /// connects without a password or UAC prompt.
  bool get tunnelSetupInstalled {
    if (kIsWeb) return false;
    if (Platform.isMacOS) return MacTunnelHelper.isInstalled;
    if (Platform.isWindows) return File('${WindowsTunnelTask().programDir}\\VERSION').existsSync();
    if (Platform.isLinux) return File(LinuxTunnelSetup.xrayPath).existsSync();
    return false;
  }

  /// Undoes Tunnel mode's one-time setup (one prompt). Returns an error
  /// message, or null.
  Future<String?> removeTunnelSetup() async {
    if (value.connection.isConnected && value.connection.mode == VpnMode.tunnel) await disconnect();
    try {
      if (Platform.isMacOS) await MacTunnelHelper().uninstall();
      if (Platform.isWindows) await WindowsTunnelTask().uninstall();
      if (Platform.isLinux) await LinuxTunnelSetup().uninstall();
      return null;
    } on XrayStartException catch (e) {
      return e.message;
    }
  }

  KillSwitch? get _killSwitch => _killSwitchInstance ??= _killSwitchFactory();

  /// Whether this platform can turn the network off itself (Android has its
  /// own "Block connections without VPN" instead).
  bool get killSwitchSupported => _killSwitch != null;

  Future<void> setKillSwitch(bool enabled) async {
    _emit(value.copyWith(settings: value.settings.copyWith(killSwitch: enabled), clearKillSwitchError: true));
    await _save();
    await _serial(_enforceKillSwitch);
  }

  /// Network off while the kill switch is on and the VPN isn't up (or on its
  /// way up); back on once the kill switch is turned off.
  Future<void> _enforceKillSwitch() async {
    final c = value.connection;
    // Reconnecting counts as up: cutting the network would only stop the
    // reconnect, and the tunnel is still there while it's only silent.
    final up = c.isOn || c.isBusy;
    if (value.settings.killSwitch && !up && !value.networkCut) {
      await _cutNetwork();
    } else if (!value.settings.killSwitch && value.networkCut) {
      await _restoreNetwork();
    }
  }

  Future<void> _cutNetwork() async {
    final ks = _killSwitch;
    if (ks == null) return;
    try {
      final state = await ks.cut();
      _cutState = state;
      await _store.saveNetworkCut(state);
      _emit(value.copyWith(networkCut: true, clearKillSwitchError: true));
    } catch (e) {
      _emit(value.copyWith(killSwitchError: 'Couldn\'t turn the network off: ${e is KillSwitchException ? e.message : e}'));
    }
  }

  Future<void> _restoreNetwork() async {
    final ks = _killSwitch;
    if (ks == null) return;
    try {
      await ks.restore(_cutState ?? const {});
      _cutState = null;
      await _store.saveNetworkCut(null);
      _emit(value.copyWith(networkCut: false, clearKillSwitchError: true));
    } catch (e) {
      _emit(value.copyWith(killSwitchError: 'Couldn\'t turn the network back on: ${e is KillSwitchException ? e.message : e}'));
    }
  }

  /// After turning adapters back on: until an interface has a routable
  /// IPv4 address (Wi-Fi joined, DHCP done), at most 25 s.
  static Future<void> _defaultWaitForNetwork() async {
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
        final up = interfaces.any((i) => i.addresses.any((a) => !a.isLoopback && !a.isLinkLocal));
        if (up) {
          await Future<void>.delayed(const Duration(seconds: 2));
          return;
        }
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  // ───────────────────────────── routing ─────────────────────────────

  Future<void> setBypassLan(bool bypass) async {
    _emit(value.copyWith(settings: value.settings.copyWith(bypassLan: bypass)));
    await _save();
    await _applySettings();
  }

  /// Saves pass-through rules (one per line) and reconnects to apply them.
  Future<CompiledRules> setRules(String text) async {
    final lines = PassThroughRules.splitLines(text);
    _emit(value.copyWith(settings: value.settings.copyWith(rules: lines)));
    await _save();
    await _applySettings();
    return _compiledUserRules;
  }

  /// The user's rules, plus those of the Iran lists that are on.
  CompiledRules get compiledRules => PassThroughRules.compile([
        ...value.settings.rules,
        if (value.settings.iranDirect) ...iranRuleLines,
        if (value.settings.iranExtra) ...IranExtraRules.ruleLines,
      ], value.assets);

  Future<void> _updateSettings(V2raySettings settings, {bool reconnect = false}) async {
    _emit(value.copyWith(settings: settings));
    await _save();
    if (reconnect) await _applySettings();
  }

  Future<void> setFragment(bool on) => _updateSettings(value.settings.copyWith(fragment: on), reconnect: true);

  Future<void> setFragmentOptions(FragmentOptions options) =>
      _updateSettings(value.settings.copyWith(fragmentOptions: options), reconnect: value.settings.fragment);

  Future<void> setBypassApps(List<String> apps) =>
      _updateSettings(value.settings.copyWith(bypassApps: apps), reconnect: !value.settings.appsOnly);

  /// "Only these apps use the VPN" instead of "these apps skip it".
  Future<void> setAppsOnly(bool on) => _updateSettings(value.settings.copyWith(appsOnly: on), reconnect: true);

  Future<void> setOnlyApps(List<String> apps) =>
      _updateSettings(value.settings.copyWith(onlyApps: apps), reconnect: value.settings.appsOnly);

  // ───────────────────────────── VPN sharing (joining) ─────────────────────────────

  /// Pairs with the device showing [code] (on this hotspot or Wi-Fi, or at
  /// [address]), or with the one whose QR code was scanned ([invite]), adds
  /// its shared VPN as a config and connects to it: a VPN that's on with
  /// another config switches over. Returns the config once it's added,
  /// while the connect goes on ([state] shows it). Throws PairingException
  /// with a message for the user.
  Future<V2rayProfile> joinShare(
    String code, {
    String? address,
    ShareInvite? invite,
    void Function(ShareJoinStep step)? onStep,
  }) async {
    final link = await share.pair(code, address: address, invite: invite, onStep: onStep);
    final parsed = ShareLinkParser.parse(link);
    final existing = value.profiles.where((p) => p.share?.hostId == parsed.share?.hostId).map((p) => p.id).toSet();
    // A device that pairs again with the same share replaces its old config.
    if (existing.isNotEmpty) {
      _emit(value.copyWith(profiles: value.profiles.where((p) => !existing.contains(p.id)).toList()));
    }
    await importText(link);
    final added = value.profileById(parsed.id) ?? parsed;
    // Paired over the sharing device's hotspot: the VPN joins it now.
    unawaited(connect(added.id).whenComplete(() {
      final c = value.connection;
      return share.finishJoin(connected: c.profileId == added.id && c.isConnected);
    }));
    return added;
  }

  Future<void> setConnectOnLaunch(bool on) => _updateSettings(value.settings.copyWith(connectOnLaunch: on));

  /// Turning it off also stops a reconnect in progress: a VPN that's up
  /// stays up as it is; one that's down stays down (and the kill switch,
  /// if on, now cuts the network).
  Future<void> setAutoReconnect(bool on) async {
    await _updateSettings(value.settings.copyWith(autoReconnect: on));
    final c = value.connection;
    if (on || !c.reconnecting) return;
    _endReconnecting();
    _emit(value.copyWith(connection: c.withReconnecting(false, error: c.isConnected ? null : c.error)));
    if (c.isConnected) {
      _startWatching();
    } else {
      onConnectionChanged?.call();
      await _serial(_enforceKillSwitch);
    }
  }

  Future<void> setNotify(bool on) => _updateSettings(value.settings.copyWith(notify: on));

  /// Earlier Android builds let flutter_v2ray copy its bundled geoip.dat and
  /// geosite.dat (27 MB) into the geo files folder on every start. IRNet
  /// never used them; remove them unless the user imported files by those
  /// names (theirs may have been replaced, but they're still theirs to keep).
  Future<void> _removePluginGeoCopies() async {
    try {
      final dir = await engine.assetDirectory();
      if (dir != null) await removeUntrackedGeoFiles(dir, value.assets.map((a) => a.fileName));
    } catch (e) {
      debugPrint('V2Ray: geo cleanup failed: $e');
    }
  }

  @visibleForTesting
  static Future<List<String>> removeUntrackedGeoFiles(Directory dir, Iterable<String> imported) async {
    final keep = imported.toSet();
    final removed = <String>[];
    for (final name in const ['geoip.dat', 'geosite.dat', 'geoip-only-cn-private.dat']) {
      if (keep.contains(name)) continue;
      final file = File(p.join(dir.path, name));
      if (await file.exists()) {
        await file.delete();
        removed.add(name);
      }
    }
    return removed;
  }

  // ───────────────────────────── Iranian sites go direct ─────────────────────────────

  /// Curated Iran rule files (Chocolate4U/Iran-v2ray-rules, "lite" builds:
  /// geoip ir/private, geosite ir/category-ir/ads), saved under their own
  /// names so they never replace the user's geoip.dat / geosite.dat.
  static const iranFiles = {'iran-geoip.dat': 'geoip-lite.dat', 'iran-geosite.dat': 'geosite-lite.dat'};
  static const iranRuleLines = ['ext:iran-geosite.dat:ir', 'ext:iran-geoip.dat:ir'];
  static const _iranSources = [
    'https://github.com/Chocolate4U/Iran-v2ray-rules/releases/latest/download/',
    'https://cdn.jsdelivr.net/gh/chocolate4u/Iran-v2ray-rules@release/',
  ];

  bool get iranRulesPresent => iranFiles.keys.every((f) => value.assets.any((a) => a.fileName == f));

  Future<void> setIranDirect(bool on) async {
    await _updateSettings(value.settings.copyWith(iranDirect: on));
    if (on && !iranRulesPresent) {
      // Without the lists there's nothing to apply: flip back, keep the error.
      if (await updateIranRules() != null && !iranRulesPresent) {
        await _updateSettings(value.settings.copyWith(iranDirect: false));
      }
    } else {
      await _applySettings();
    }
  }

  /// Downloads (through the VPN when connected) and checks the Iran rule
  /// files. Returns an error message, or null.
  Future<String?> updateIranRules() async {
    if (value.iranRules.updating) return null;
    _emit(value.copyWith(iranRules: IranRulesStatus(updatedAt: value.iranRules.updatedAt, updating: true)));
    String? error;
    try {
      for (final entry in iranFiles.entries) {
        final bytes = await _downloadIranFile(entry.value);
        await _storeGeoAsset(entry.key, bytes, requireTag: 'ir');
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      await _store.saveIranRulesUpdated(now);
      _emit(value.copyWith(iranRules: IranRulesStatus(updatedAt: now)));
      await _applySettings();
    } catch (e) {
      error = e is FormatException ? e.message : 'Couldn\'t download the Iran rules: $e';
      _emit(value.copyWith(iranRules: IranRulesStatus(updatedAt: value.iranRules.updatedAt, error: error)));
    }
    return error;
  }

  Future<Uint8List> _downloadIranFile(String name) async {
    Object? lastError;
    for (final base in _iranSources) {
      final client = _httpClient();
      try {
        final r = await client.get(Uri.parse('$base$name')).timeout(const Duration(seconds: 90));
        if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
        // The release publishes a checksum next to each file.
        try {
          final sum = await client.get(Uri.parse('$base$name.sha256sum')).timeout(const Duration(seconds: 20));
          if (sum.statusCode == 200) {
            final expected = sum.body.trim().split(RegExp(r'\s+')).first.toLowerCase();
            if (sha256.convert(r.bodyBytes).toString() != expected) throw 'checksum mismatch';
          }
        } on TimeoutException {
          // No checksum reachable: the file is still checked as a geo list below.
        }
        return r.bodyBytes;
      } catch (e) {
        lastError = e;
      } finally {
        client.close();
      }
    }
    throw 'from GitHub and jsDelivr ($lastError)';
  }

  // ───────────────────────────── Iranian extra rules ─────────────────────────────

  bool get extraRulesPresent => IranExtraRules.files.every((f) => value.assets.any((a) => a.fileName == f));

  /// The files hold the list this version of IRNet comes with.
  bool _extraFilesChecked = false;

  /// Turns the Iranian extra rules on or off. Returns an error message, or null.
  Future<String?> setIranExtra(bool on) async {
    if (on) {
      try {
        await _writeExtraFiles();
      } catch (e) {
        return e is FormatException ? e.message : 'Couldn\'t set up the Iranian extra rules: $e';
      }
    }
    await _updateSettings(value.settings.copyWith(iranExtra: on), reconnect: true);
    return null;
  }

  /// Writes the extra rules' .dat files where they're missing or hold another
  /// version's lists.
  Future<void> _writeExtraFiles() async {
    if (_extraFilesChecked && extraRulesPresent) return;
    final dir = await engine.assetDirectory();
    if (dir == null) throw const FormatException('Geo files aren\'t supported on this platform');
    Future<Uint8List> read(String asset) async => Uint8List.sublistView(await _loadAsset(asset));
    final files = await compute(buildExtraFiles, (
      ips: await read(IranExtraRules.ipsAsset),
      domains: await read(IranExtraRules.domainsAsset),
    ));
    for (final MapEntry(key: name, value: bytes) in files.entries) {
      final file = File(p.join(dir.path, name));
      final current = value.assets.any((a) => a.fileName == name) &&
          await file.exists() &&
          listEquals(await file.readAsBytes(), bytes);
      if (!current) await _storeGeoAsset(name, bytes, requireTag: IranExtraRules.tag);
    }
    _extraFilesChecked = true;
  }

  /// Before connecting: an update of IRNet may have brought a newer list. The
  /// files from before still work if this fails.
  Future<void> _refreshExtraFiles() async {
    try {
      await _writeExtraFiles();
    } catch (e) {
      debugPrint('V2Ray: refreshing the Iranian extra rules failed: $e');
    }
  }

  CompiledRules get _compiledUserRules => PassThroughRules.compile(value.settings.rules, value.assets);

  Future<void> addRule(String rule) async {
    if (value.settings.rules.contains(rule)) return;
    await setRules([...value.settings.rules, rule].join('\n'));
  }

  // ───────────────────────────── geo assets ─────────────────────────────

  /// Validates and stores a geoip/geosite .dat file. Returns the asset, or
  /// throws a [FormatException] with a user-facing message.
  Future<GeoAsset> importGeoAsset(String fileName, Uint8List bytes) async {
    final asset = await _storeGeoAsset(fileName, bytes);
    await _applySettings();
    return asset;
  }

  Future<GeoAsset> _storeGeoAsset(String fileName, Uint8List bytes, {String? requireTag}) async {
    final dir = await engine.assetDirectory();
    if (dir == null) throw const FormatException('Geo files aren\'t supported on this platform');
    final info = await compute(inspectGeoFile, bytes);
    if (info == null) {
      throw const FormatException('That file isn\'t a geoip or geosite .dat file');
    }
    if (requireTag != null && !info.tags.contains(requireTag)) {
      throw FormatException('$fileName has no "$requireTag" list');
    }
    var name = sanitizeGeoFileName(fileName);
    // Xray's built-in prefixes expect these exact names for these kinds.
    if (name == 'geoip.dat' && info.kind == GeoKind.site) name = 'geosite.dat';
    if (name == 'geosite.dat' && info.kind == GeoKind.ip) name = 'geoip.dat';
    // Beside the old file, then over it: a write that fails leaves the old one
    // whole. Not a .dat name, which the tunnel helpers would copy.
    final fresh = File(p.join(dir.path, '$name.new'));
    try {
      await fresh.writeAsBytes(bytes, flush: true);
      await fresh.rename(p.join(dir.path, name));
    } catch (_) {
      try {
        await fresh.delete();
      } catch (_) {}
      rethrow;
    }
    final asset = GeoAsset(
      fileName: name,
      kind: info.kind,
      size: bytes.length,
      tags: info.tags,
      importedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _emit(value.copyWith(assets: [
      ...value.assets.where((a) => a.fileName != name),
      asset,
    ]..sort((a, b) => a.fileName.compareTo(b.fileName))));
    await _save();
    return asset;
  }

  Future<void> removeGeoAsset(String fileName) async {
    final dir = await engine.assetDirectory();
    if (dir != null) {
      try {
        await File(p.join(dir.path, fileName)).delete();
      } catch (_) {}
    }
    _emit(value.copyWith(assets: value.assets.where((a) => a.fileName != fileName).toList()));
    // The Iran preset can't work without its files.
    if (iranFiles.containsKey(fileName) && value.settings.iranDirect) {
      _emit(value.copyWith(settings: value.settings.copyWith(iranDirect: false)));
    }
    if (IranExtraRules.files.contains(fileName) && value.settings.iranExtra) {
      _emit(value.copyWith(settings: value.settings.copyWith(iranExtra: false)));
    }
    await _save();
    // Rules that used it now drop out; apply that.
    await _applySettings();
  }
}
