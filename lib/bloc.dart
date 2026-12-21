import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:ir_net/data/kerio.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/utils/cmd.dart';
import 'package:ir_net/utils/ip_lookup.dart';
import 'package:ir_net/utils/leak_checker.dart';
import 'package:ir_net/utils/local_network.dart';
import 'package:ir_net/utils/path_monitor.dart';
import 'package:ir_net/utils/quality_probes.dart';
import 'package:ir_net/utils/physical_link.dart';
import 'package:ir_net/utils/platform.dart';
import 'package:ir_net/utils/service_checker.dart';
import 'package:ir_net/utils/update_checker.dart';
import 'package:ir_net/utils/update_installer_stub.dart'
    if (dart.library.ffi) 'package:ir_net/utils/update_installer_native.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:ir_net/utils/app_info.dart';
import 'package:ir_net/utils/system_tray.dart';
import 'package:latlng/latlng.dart';
import 'package:rxdart/rxdart.dart';

import 'shield/shield_monitor.dart';
import 'shield/shield_report.dart';
import 'v2ray/vpn_engine.dart';
import 'assessment_bloc.dart';
import 'call_devices_bloc.dart';
import 'quality_bloc.dart';
import 'speed_bloc.dart';
import 'usage_bloc.dart';
import 'v2ray_bloc.dart';
import 'utils/kerio.dart';
import 'utils/notifier.dart';

class AppBloc with AppSystemTray {
  static const platform = MethodChannel('ir_net/system_events');

  final _latLng = StreamController<LatLng>();
  final _ipLookupResult = BehaviorSubject();
  // Broadcast so the leak-input field can re-subscribe each time the Leak
  // section is mounted (it is created/disposed on navigation).
  final _clearLeakInput = PublishSubject<void>();
  final _leakChecklist = BehaviorSubject<List<LeakItem>>();
  final _localNetwork = BehaviorSubject<LocalNetworksResult>();
  final _kerioBalance = BehaviorSubject<KerioBalance>();

  late final shield = ShieldMonitor(
    route: _shieldRoute,
    monitorInBackground: !kIsWeb && Platform.isAndroid,
    onExposure: (count) => _showToast(
      'Your previous public IP was visible in $count protocol ${count == 1 ? 'check' : 'checks'}.',
      title: 'Connection shield',
      id: 'shield-exposure',
    ),
    routeChanges: () => v2ray.state
        .map((s) => (s.loaded, s.connection.phase, s.connection.changing, s.connection.since,
            s.connection.profileId, s.connection.activeProfileId, s.networkCut))
        .distinct()
        .skip(1),
  );
  AppLifecycleListener? _shieldLifecycle;

  ShieldRoute? _shieldRoute() {
    final s = v2ray.value;
    if (!s.loaded || s.connection.isBusy || s.connection.changing || s.networkCut) return null;
    final engine = v2ray.engine;
    final coreProxy = s.connection.httpProxy ?? (engine is DesktopVpnEngine ? engine.diagnosticProxy : null);
    final connected = s.connection.isConnected;
    final id = s.connection.profileId;
    return (
      vpn: connected && id != null
          ? (profileId: id, activeId: s.connection.activeProfileId, since: s.connection.since)
          : null,
      mode: connected ? s.connection.mode ?? s.mode : null,
      proxy: connected ? coreProxy : _proxyServer,
      udpProxy: v2ray.udpProxy,
      android: !kIsWeb && Platform.isAndroid,
    );
  }

  QualityBloc? _quality;
  UsageBloc? _usage;
  V2rayBloc? _v2ray;
  SpeedTestBloc? _speed;

  /// Network quality monitoring (probes are attributed to the public IP).
  QualityBloc get quality => _quality ??= QualityBloc(
        proxy: () => _effectiveProxy,
        udpProxy: () => _v2ray?.udpProxy,
        onRecovered: () => _checkIpLocation(),
        path: PhysicalLinkReader.isSupported ? PathMonitor() : null,
        vpnName: () {
          final vpn = _v2ray?.value.connection;
          if (vpn == null || !vpn.isConnected) return null;
          return vpn.profileName ?? 'IRNet VPN';
        },
      );

  /// The V2Ray VPN.
  V2rayBloc get v2ray => _v2ray ??= V2rayBloc(onConnectionChanged: onVpnChanged);

  @visibleForTesting
  set v2ray(V2rayBloc value) => _v2ray = value;

  /// IRNet's own requests follow the VPN's local proxy while it is connected
  /// (desktop proxy mode, and Android, where the tunnel excludes IRNet), else
  /// the Windows system proxy.
  String? get _effectiveProxy => _v2ray?.localProxy ?? _proxyServer;

  @visibleForTesting
  set quality(QualityBloc value) => _quality = value;

  /// The speed test. Its requests follow the same proxy as IRNet's other
  /// checks, so on Android (where IRNet is outside its own VPN) it measures
  /// the VPN rather than the bare line.
  SpeedTestBloc get speed => _speed ??= SpeedTestBloc(proxy: () => _effectiveProxy, via: _speedTestVia);

  @visibleForTesting
  set speed(SpeedTestBloc value) => _speed = value;

  AssessmentBloc? _assessment;

  /// "Assess connection": the monitored sites, ping and a speed test, rated
  /// 1–10. Not on the web, where none of its checks can run.
  AssessmentBloc get assessment => _assessment ??= AssessmentBloc(
        sites: () => [for (final item in _leakChecklist.valueOrNull ?? const <LeakItem>[]) item.url],
        checkSite: (url) async => (await _leakChecker.check(url, proxy: _effectiveProxy)).ok,
        prober: () => HttpsProber(proxy: () => _effectiveProxy),
        throughput: SpeedTestThroughput(speed),
      );

  @visibleForTesting
  set assessment(AssessmentBloc value) => _assessment = value;

  /// The connection a speed test measures, for its history.
  String? _speedTestVia() {
    final vpn = _v2ray?.value.connection;
    final ip = _ipLookupResult.valueOrNull;
    final country = ip is Map ? ip['country'] as String? : null;
    final isp = ip is Map ? ip['isp'] as String? : null;
    final parts = <String>[];
    if (vpn != null && vpn.isConnected) {
      parts.add(vpn.profileName == null ? 'IRNet VPN' : 'VPN ${vpn.profileName}');
    } else if (isp != null) {
      parts.add(isp);
    }
    if (country != null) parts.add(country);
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// Per-app / per-destination traffic.
  UsageBloc get usage => _usage ??= UsageBloc(httpClient: () => _client);

  CallDevicesBloc? _devices;

  /// The Call quality section's microphone, speaker and camera check. Its
  /// devices are only open while the section is on screen.
  CallDevicesBloc get devices => _devices ??= CallDevicesBloc();

  @visibleForTesting
  set devices(CallDevicesBloc value) => _devices = value;

  ServiceMonitor? _services;

  /// Whether Gemini, ChatGPT and Firebase & Google services accept
  /// where IRNet's traffic appears to come from (Site leaks).
  ServiceMonitor get services =>
      _services ??= ServiceMonitor(proxy: () => _effectiveProxy, onLeakChanged: _updateCountryTrayIcon);

  @visibleForTesting
  set services(ServiceMonitor value) => _services = value;

  /// A phone with IRNet in the background: nothing shows the services'
  /// status there (no tray), so they aren't checked.
  bool _inBackground = false;

  /// Checks the well-known services unless the last check is younger than
  /// [maxAge] (their monitor's interval by default; zero when the route may
  /// have just changed).
  void _checkServices([Duration? maxAge]) {
    if (kIsWeb || _inBackground) return; // The web can't: it needs native sockets.
    unawaited(services.check(maxAge: maxAge));
  }

  @visibleForTesting
  set usage(UsageBloc value) => _usage = value;

  bool _isPingingGoogle = false;

  /// Reachability checks (IP lookups, the Google ping) that failed in a row.
  /// One is a slow moment on a busy line; the tray waits for a second.
  int _netFailures = 0;

  /// Bumped when the route changes, so a ping's late answer is dropped.
  int _routes = 0;

  /// Rechecks the line after a failed check, less often while it keeps
  /// failing, until a check gets through.
  Timer? _recheck;

  /// Waits before each recheck, by failures in a row so far (the last one
  /// repeats), never longer than the leak check interval.
  @visibleForTesting
  List<Duration> recheckDelays = const [
    Duration(seconds: 5),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
  ];

  /// The tray shows "Network error" or "OFFLINE" rather than the country.
  bool _trayShowsTrouble = false;

  bool _foundALeakedSite = false;
  String? _proxyServer;
  String? _leakInput;

  Stream<LatLng> get latLng => _latLng.stream;
  Stream get ipLookupResult => _ipLookupResult.stream;
  Stream get clearLeakInput => _clearLeakInput.stream;
  Stream<List<LeakItem>> get leakChecklist => _leakChecklist.stream;
  Stream<LocalNetworksResult> get localNetwork => _localNetwork.stream;
  Stream<KerioBalance> get kerioBalance => _kerioBalance.stream;

  /// Creates the client for Kerio requests; tests swap in a fake.
  @visibleForTesting
  http.Client Function() kerioClient = http.Client.new;

  /// Creates the client for the public IP lookup; tests swap in a fake.
  @visibleForTesting
  late http.Client Function() ipLookupClient = () => _client;

  /// Creates the client for the Google ping; tests swap in a fake.
  @visibleForTesting
  late http.Client Function() pingClient = () => _client;

  /// Lookups are numbered as they start, and can finish out of order or after
  /// the route has changed (one asked for before the VPN connected, say). An
  /// answer to lookup [_ipLookupSettled] or an earlier one is out of date.
  int _ipLookupsStarted = 0;
  int _ipLookupSettled = 0;

  /// Lookups that failed in a row.
  int _ipLookupFailures = 0;

  /// The last address found, also once it's no longer shown.
  String? _lastPublicIp;

  void onLeakInputChanged(String value) {
    _leakInput = value;
  }

  void initialize() {
    initSystemTray();
    _runIpCheckInfinitely();
    _runKerioCheckInfinitely();
    _subscribeConnectivityChange();
    _loginKerio(false);
    _initializeLeakChecklist();
    _initializeNativeChannel();
    quality.initialize();
    usage.initialize();
    v2ray.initialize();
    speed.initialize();
    unawaited(speed.checkPing());
    if (kIsWeb || Platform.isAndroid || Platform.isIOS) {
      void lifecycle(AppLifecycleState state) {
        final background = state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached;
        shield.setBackground(background);
        quality.setBackground(background);
        final wasInBackground = _inBackground;
        _inBackground = background;
        // Back in front: the services' last check may be old.
        if (wasInBackground && !background) _checkServices();
      }

      _shieldLifecycle = AppLifecycleListener(onStateChange: lifecycle);
      final current = WidgetsBinding.instance.lifecycleState;
      if (current != null) lifecycle(current);
    }
    unawaited(shield.initialize());
    _startUpdateChecks();
  }

  /// Re-checks IP, leaks and ping right after the VPN connects or drops.
  @visibleForTesting
  void onVpnChanged() {
    _onRouteChanged();
    quality.onNetworkChanged();
    _handleRefresh();
  }

  void _initializeNativeChannel() {
    platform.setMethodCallHandler((call) async {
      if (call.method == 'onMacOsSleep'
          || call.method == 'onWindowsSleep'
          || call.method == 'onLinuxSleep') {
        await _onSleep();
      } else if (call.method == 'onMacOsWake' 
          || call.method == 'onWindowsWake' 
          || call.method == 'onLinuxWake') {
        await _onWake();
      } else if (call.method == 'onIpChanged') {
        // Android: IpMonitor's lookups, also the ones it makes by itself when
        // the network or VPN changes.
        final args = call.arguments;
        if (args is Map && args['countryCode'] != null) {
          final data = Map<String, dynamic>.from(args);
          final token = data.remove('shieldToken') as String?;
          _applyIpLookup(data, shieldToken: token);
        } else {
          // Offline, or it gave up after a few tries (its own retries are
          // the second failure here).
          _forgetIpLookup();
          _netFailures = 2;
          _reportNetworkTrouble();
        }
      } else if (call.method == 'onExitRequested') {
        // "Exit IRNet" in the Android notification.
        onExitClick();
      } else if (call.method == 'onDisconnectRequested') {
        // "Disconnect" in the Android notification while the VPN is on.
        await v2ray.disconnect();
      } else if (call.method == 'onConnectRequested') {
        // The "IRNet VPN" Quick Settings tile.
        await v2ray.connect();
      }
    });
  }

  /// "Stop on sleep" took effect: IRNet's checks wait for the wake.
  bool _asleep = false;

  Future<void> _onSleep() async {
    shield.setSleeping(true);
    _recheck?.cancel();
    await quality.onSleep();
    if (!await AppSharedPreferences.stopOnSleep) return;
    _asleep = true;
    // The OS may suspend IRNet before this finishes; it then completes on wake.
    await v2ray.stopForSleep();
  }

  Future<void> _onWake() async {
    final paused = _asleep;
    _asleep = false;
    _onRouteChanged(); // it may have woken up somewhere else
    shield.setSleeping(false);
    quality.onWake();
    v2ray.onNetworkChanged();
    if (paused) unawaited(v2ray.resumeAfterSleep());
    await Future.delayed(const Duration(seconds: 3));
    _handleRefresh();
  }

  void _initializeLeakChecklist() async {
    await _updateLeakChecklist();
    _verifyLeakedSites();
  }

  void onDeleteLeakItemClick(LeakItem item) async {
    await AppSharedPreferences.removeFromLeakChecklist(item.url);
    await _updateLeakChecklist();
    // The tray's "Leaked" may have come from the site just removed.
    final leaked = _leakChecklist.value.any((e) => e.status == LeakStatus.failed);
    if (leaked != _foundALeakedSite) {
      _foundALeakedSite = leaked;
      _updateCountryTrayIcon();
    }
  }

  void onAddLeakItemClick() async {
    final input = _leakInput?.trim() ?? '';
    if (input.isEmpty) {
      _showToast('No input entered!');
      return;
    }
    // ";" separates the stored sites: one entry would become several.
    if (input.contains(';')) {
      _showToast('Enter one site at a time.');
      return;
    }
    if ((await AppSharedPreferences.leakChecklist).contains(input)) {
      _showToast('Repetitive input not allowed!');
      return;
    }
    await AppSharedPreferences.addToLeakChecklist(input);
    await _updateLeakChecklist();
    _clearLeakInput.add(null);
    _leakInput = null;
    // Checked now rather than at the next round.
    if (!kIsWeb) {
      for (final item in _leakChecklist.value) {
        if (item.url == input && item.status == null) unawaited(_checkLeakedSite(item, _leakRound));
      }
    }
  }

  void onKerioLoginClick() async {
    await _loginKerio(true);
    _checkKerioBalance();
  }

  Future<void> _loginKerio(bool manual) async {
    var auto = await AppSharedPreferences.kerioAutoLogin;
    if (!manual && !auto) {
      return Future.value();
    }
    await KerioUtils.login(client: kerioClient);
  }

  /// Reads the sites back after one was added or removed. The others keep
  /// their rows, with their last result and any check still running.
  Future<void> _updateLeakChecklist() async {
    final known = {for (final item in _leakChecklist.valueOrNull ?? const <LeakItem>[]) item.url: item};
    _leakChecklist.value = (await AppSharedPreferences.leakChecklist).map((e) => known[e] ?? LeakItem(e)).toList();
  }

  void _verifyLeakedSites() async {
    if (kIsWeb) return; // The monitored-site checker needs native sockets.
    _checkServices();
    final round = ++_leakRound;
    _foundALeakedSite = false;
    _updateCountryTrayIcon();
    final checklist = _leakChecklist.valueOrNull;
    if (checklist != null) {
      for (var item in checklist) {
        _checkLeakedSite(item, round);
      }
    }
  }

  /// Numbers the rounds of site checks, so a slow check from an older round
  /// can't flag a leak after a newer round has started over.
  int _leakRound = 0;

  /// When the network, the VPN or the proxy last changed.
  DateTime? _routeChangedAt;

  /// How long after a switch a failed site is checked once more before it
  /// counts: connections that were open across the switch fail for a moment.
  static const leakRetryWindow = Duration(seconds: 30);

  bool get _justSwitched {
    final at = _routeChangedAt;
    return at != null && DateTime.now().difference(at) < leakRetryWindow;
  }

  http.Client get _client {
    if (kIsWeb) return http.Client();
    final httpClient = HttpClient();
    final proxy = _effectiveProxy;
    if (proxy != null) {
      httpClient.findProxy = (uri) {
        return 'PROXY $proxy';
      };
    } else {
      httpClient.findProxy = null;
    }
    return IOClient(httpClient);
  }

  /// Checks the monitored sites; tests swap in a fake.
  @visibleForTesting
  LeakChecker leakChecker = LeakChecker();

  Future<void> _checkLeakedSite(LeakItem item, int round) async {
    item.status = LeakStatus.loading;
    _replaceLeakItemInChecklist(item);
    // Right after a switch, a failure gets one more try (with the proxy as
    // it is by then) before the site shows as unreachable.
    // It is asked once the first try has failed, so a switch made meanwhile counts.
    final result = await leakChecker.check(item.url,
        proxy: _effectiveProxy, retry: () => _justSwitched, retryProxy: () => _effectiveProxy);
    if (round != _leakRound) return; // a newer round checks it again
    // Removed meanwhile: its result must not flag a leak.
    if (!_leakChecklist.value.any((e) => identical(e, item))) return;
    item.status = result.ok ? LeakStatus.passed : LeakStatus.failed;
    item.ms = result.ms;
    item.failure = result.failure;
    // Windows: the system proxy IRNet was following has gone away.
    if (result.failure?.detail.contains('The remote computer refused the network connection.') == true) {
      _proxyServer = null;
    }
    if (item.status == LeakStatus.failed) {
      _foundALeakedSite = true;
      _updateCountryTrayIcon();
    }
    _replaceLeakItemInChecklist(item);
  }

  void _replaceLeakItemInChecklist(LeakItem item) {
    _leakChecklist.value = _leakChecklist.value.map((e) => e.url == item.url ? item : e).toList();
  }

  /// Set once connectivity_plus fails for want of a system D-Bus (Linux):
  /// every later check would fail the same way and leave a client open.
  /// Other failures (NetworkManager restarting) only fail that one check.
  bool _connectivityUnavailable = false;

  void _noteConnectivityError(Object e) {
    // dbus can't open the bus's socket: there is no system D-Bus here.
    if (e is SocketException) _connectivityUnavailable = true;
  }

  void _subscribeConnectivityChange() {
    // On Linux, connectivity_plus starts watching NetworkManager in an async
    // onListen: without a system D-Bus (containers, WSL, minimal installs)
    // its failure goes to the zone that listened, not to the stream. The
    // handler itself runs back in this zone, so its own errors still report.
    final zone = Zone.current;
    void unwatched(Object e) {
      _noteConnectivityError(e);
      debugPrint('Network changes can\'t be watched: $e');
    }

    runZonedGuarded(() {
      Connectivity().onConnectivityChanged.listen(
        (result) => zone.run(() => onConnectivityChanged(result)),
        onError: unwatched,
      );
    }, (e, _) => unwatched(e));
  }

  @visibleForTesting
  Future<void> onConnectivityChanged(List<ConnectivityResult> result) async {
    if (_asleep) return; // network blips while asleep; the wake refreshes everything
    _onRouteChanged();
    final online = !result.contains(ConnectivityResult.none);
    shield.setOnline(online);
    if (online) shield.networkChanged();
    quality.onNetworkChanged();
    v2ray.onNetworkChanged();
    if (result.contains(ConnectivityResult.none)) {
      unawaited(_refreshLocalNetwork());
      _setTrayOffline();
    } else {
      await _checkProxySettings();
      _checkIpLocation();
      _checkServices(Duration.zero);
      _verifyLeakedSites();
      unawaited(speed.checkPing());
    }
  }

  void _runIpCheckInfinitely() async {
    _leakCheckInterval.add(await AppSharedPreferences.leakCheckInterval);
    while (true) {
      if (!_asleep) {
        await _checkProxySettings();
        _verifyLeakedSites();
        _checkIpLocation(force: false);
      }
      await untilNextLeakCheck();
    }
  }

  /// Seconds between the checks of the IP, the proxy and the monitored sites
  /// (Settings › Leak check interval).
  final _leakCheckInterval =
      BehaviorSubject<int>.seeded(AppSharedPreferences.defaultLeakCheckInterval);
  Stream<int> get leakCheckInterval => _leakCheckInterval.stream;

  /// Completes the wait between checks early (with true) when the interval
  /// changes.
  Completer<bool>? _leakIntervalChanged;

  /// Waits one interval. A new interval starts the wait over, so a shorter
  /// one takes effect at once instead of after the old, longer wait.
  @visibleForTesting
  Future<void> untilNextLeakCheck() async {
    while (true) {
      final changed = _leakIntervalChanged = Completer<bool>();
      final timer = Timer(Duration(seconds: _leakCheckInterval.value), () {
        if (!changed.isCompleted) changed.complete(false);
      });
      final restart = await changed.future;
      timer.cancel();
      if (!restart) return;
    }
  }

  Future<void> setLeakCheckInterval(int seconds) async {
    if (!AppSharedPreferences.leakCheckIntervals.contains(seconds)) return;
    await AppSharedPreferences.setLeakCheckInterval(seconds);
    if (seconds == _leakCheckInterval.value) return;
    _leakCheckInterval.add(seconds);
    final changed = _leakIntervalChanged;
    if (changed != null && !changed.isCompleted) changed.complete(true);
  }

  void _runKerioCheckInfinitely() async {
    while (true) {
      if (!_asleep) _checkKerioBalance();
      await Future.delayed(const Duration(seconds: 20));
    }
  }

  void _pingGoogle() async {
    if (kIsWeb) return; // A browser cannot send this cross-origin native reachability probe.
    if (_isPingingGoogle) return;
    _isPingingGoogle = true;
    final route = _routes;
    bool reached;
    final client = pingClient();
    try {
      final url = Uri.parse('https://google.com');
      await client.head(url).timeout(const Duration(seconds: 5));
      reached = true;
    } on TimeoutException {
      reached = false;
    } on SocketException catch (ex) {
      // No name lookup, no route, or the proxy IRNet followed is gone.
      _checkNetworkRefuseException(ex);
      reached = false;
    } on Exception {
      // Any other failure is an answer, and none is a bug to report: a
      // connection dropped mid-answer (package:http's plain
      // ClientException), and TLS failures package:http passes on as they
      // are (a handshake a VPN change or a filter cut off, a filter's or
      // captive portal's certificate).
      reached = true;
    } finally {
      _isPingingGoogle = false;
      client.close();
    }
    // The route changed meanwhile: this answer is the old route's.
    if (route != _routes) return;
    if (reached) {
      _onNetworkReached();
    } else {
      _onNetworkCheckFailed();
    }
  }

  /// A lookup or the ping failed. A first failure only rechecks soon; from
  /// the second in a row on, the tray says what's wrong.
  void _onNetworkCheckFailed() {
    if (++_netFailures >= 2) {
      _reportNetworkTrouble();
    } else {
      _scheduleRecheck();
    }
  }

  /// A lookup or the ping got through: the line works, if slowly.
  void _onNetworkReached() {
    _netFailures = 0;
    _recheck?.cancel();
    // Phones have no tray: a new lookup here would only fail again (Android
    // reports its failures as two in a row) and loop with the recheck.
    if (!_trayShowsTrouble || !PlatformUtils.isDesktop) return;
    if (_ipLookupResult.valueOrNull != null) {
      _updateCountryTrayIcon();
    } else {
      // Where it comes out isn't known: the plain globe until a lookup says.
      _showTrayCountry(null);
      _checkIpLocation();
    }
  }

  /// Only the tray shows what a recheck finds, so phones and the web don't.
  void _scheduleRecheck() {
    if (!PlatformUtils.isDesktop || _asleep || (_recheck?.isActive ?? false)) return;
    final index = (_netFailures - 1).clamp(0, recheckDelays.length - 1);
    var wait = recheckDelays[index];
    final cap = Duration(seconds: _leakCheckInterval.value);
    if (wait > cap) wait = cap;
    _recheck = Timer(wait, () {
      if (!_asleep) _pingGoogle();
    });
  }

  void _checkNetworkRefuseException(Exception ex) {
    if (ex is SocketException &&
        ex.message.startsWith('The remote computer refused the network connection.')) {
      _proxyServer = null;
    }
  }

  /// Looks up where the traffic comes out. [force] skips a recent answer
  /// (Android reuses one under 15 s old for the periodic check).
  Future<void> _checkIpLocation({bool force = true}) async {
    if (!kIsWeb && Platform.isAndroid) return _requestAndroidIpLookup(force: force);
    final lookup = ++_ipLookupsStarted;
    final shieldToken = shield.lookupTokenFor(_effectiveProxy);
    final Map json;
    try {
      // ip-api.com, then geojs.io, then ipwho.is. A page served over HTTPS
      // can't reach ip-api.com (plain HTTP only).
      json = await lookupPublicIp(ipLookupClient, plainHttp: !(kIsWeb && Uri.base.scheme == 'https'));
    } on Exception catch (ex) {
      if (lookup <= _ipLookupSettled) return;
      _checkNetworkRefuseException(ex);
      // One miss is a hiccup; after a second, nobody knows where this comes out.
      if (++_ipLookupFailures >= 2) _forgetIpLookup();
      _onNetworkCheckFailed();
      return;
    }
    if (lookup <= _ipLookupSettled) return;
    _ipLookupSettled = lookup;
    _ipLookupFailures = 0;
    _applyIpLookup(json, shieldToken: shieldToken);
  }

  /// The network, the VPN or the proxy changed: the address and location on
  /// screen are the old route's, and so are the answers still on their way.
  void _onRouteChanged() {
    _routeChangedAt = DateTime.now();
    _ipLookupSettled = _ipLookupsStarted;
    _ipLookupFailures = 0;
    _routes++;
    _netFailures = 0;
    _recheck?.cancel();
    _forgetIpLookup();
  }

  /// Shows no address or location until a lookup finds one.
  void _forgetIpLookup() {
    if (_ipLookupResult.valueOrNull != null) _ipLookupResult.value = null;
  }

  void _applyIpLookup(dynamic json, {required String? shieldToken}) {
    final previousIp = _lastPublicIp;
    if (json is Map && json['query'] is String) _lastPublicIp = json['query'];
    final lat = json['lat'], lon = json['lon'];
    if (lat is num && lon is num) {
      _latLng.sink.add(LatLng(lat.toDouble(), lon.toDouble()));
    }
    if (json is Map && json['query'] is String && json['countryCode'] is String) {
      shield.onPublicIp(json['query'], json['countryCode'], token: shieldToken);
    }
    _ipLookupResult.value = json;
    quality.onIpLookup(json);
    // A lookup got through.
    _netFailures = 0;
    _recheck?.cancel();
    _updateCountryTrayIcon();
    // Another exit (an Auto group switched servers, say) may be one a service
    // refuses. A VPN change has just checked them already.
    if (previousIp != null && json is Map && json['query'] != previousIp) {
      _checkServices(const Duration(seconds: 15));
    }
  }

  /// On Android the lookup runs natively (IpMonitor.kt), which keeps the
  /// notification current even while the UI isn't running; the answer comes
  /// back as "onIpChanged". IRNet is outside its own VPN there, so lookups
  /// go through the VPN's local proxy while it's connected.
  Future<void> _requestAndroidIpLookup({required bool force}) async {
    try {
      final vpn = _v2ray?.value.connection;
      await platform.invokeMethod('lookupIp', {
        'proxy': _effectiveProxy,
        'shieldToken': shield.lookupTokenFor(_effectiveProxy),
        'maxAgeMs': force ? 0 : 15000,
        // Named in the notification while the VPN is connected.
        'vpnName': vpn != null && vpn.isConnected ? vpn.profileName : null,
      });
    } on PlatformException catch (e) {
      debugPrint('IP lookup request failed: $e');
    } on MissingPluginException catch (e) {
      debugPrint('IP lookup not available: $e');
    }
  }

  final _localNetworkReader = LocalNetworkReader();
  int _localNetworkReads = 0;

  // ───────────────────────────── updates ─────────────────────────────

  final _update = BehaviorSubject<UpdateInfo?>.seeded(null);

  /// A newer IRNet release on GitHub, while there is one to show.
  Stream<UpdateInfo?> get update => _update.stream;
  Timer? _updateTimer;

  void _startUpdateChecks() {
    unawaited(Future.delayed(const Duration(seconds: 8), checkForUpdate));
    _updateTimer?.cancel();
    _updateTimer = Timer.periodic(const Duration(hours: 6), (_) => checkForUpdate());
  }

  /// Asks GitHub for the latest release (through the VPN's proxy when it's
  /// on). A failed check keeps the last answer.
  Future<void> checkForUpdate() async {
    if (!await AppSharedPreferences.checkForUpdates) {
      _update.value = null;
      return;
    }
    if (AppInfo.version.isEmpty) return;
    final client = _client;
    try {
      var info = await UpdateChecker(client: client).newerThan(AppInfo.version);
      if (info != null && info.version == await AppSharedPreferences.dismissedUpdate) info = null;
      // A newer release replaces a finished or failed install of the last one.
      if (info?.version != _update.valueOrNull?.version && _updateDownload == null) {
        _updateInstall.value = UpdateInstallState.idle;
      }
      _update.value = info;
    } catch (e) {
      debugPrint('Update check failed: $e');
    } finally {
      client.close();
    }
  }

  /// Opens the release page, where the downloads are.
  void openUpdate() {
    final url = _update.valueOrNull?.url ?? UpdateChecker.releasesPage;
    launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  final _updateInstall = BehaviorSubject<UpdateInstallState>.seeded(UpdateInstallState.idle);
  UpdateDownload? _updateDownload;

  /// What "Install update" is doing (download progress, errors).
  Stream<UpdateInstallState> get updateInstall => _updateInstall.stream;

  /// This platform's installer in [info], or null where IRNet can't install
  /// itself (iOS, web) or the release has no file for this platform: the
  /// banner then only links to the release page.
  UpdateAsset? updateAssetFor(UpdateInfo info) {
    final os = updateOs;
    if (kIsWeb || os == null) return null;
    return UpdateChecker.assetFor(info.assets, os: os, arch: updateArch);
  }

  /// Downloads this platform's installer from the release, checks it, and
  /// starts it. On Windows the installer replaces IRNet's files, so IRNet
  /// stops the VPN and quits; the installer starts it again when it's done.
  Future<void> installUpdate() async {
    final info = _update.valueOrNull;
    final asset = info == null ? null : updateAssetFor(info);
    if (asset == null || _updateDownload != null) {
      if (asset == null) openUpdate();
      return;
    }
    final download = _updateDownload = UpdateDownload(client: _client, asset: asset);
    _updateInstall.value = UpdateInstallState(UpdateStage.downloading, total: asset.size);
    String? path;
    try {
      path = await download.start(onProgress: (received, total) {
        if (identical(_updateDownload, download)) {
          _updateInstall.value = UpdateInstallState(UpdateStage.downloading, received: received, total: total);
        }
      });
      _updateInstall.value = const UpdateInstallState(UpdateStage.installing);
      final launch = await launchUpdate(path);
      _updateInstall.value = switch (launch) {
        UpdateLaunch.quit => const UpdateInstallState(UpdateStage.installing, message: 'Closing IRNet to update…'),
        UpdateLaunch.opened => const UpdateInstallState(UpdateStage.done, message: 'Installer opened.'),
        UpdateLaunch.shown => const UpdateInstallState(UpdateStage.done, message: 'Downloaded. Open the file to install.'),
        UpdateLaunch.needsPermission => const UpdateInstallState(UpdateStage.idle,
            message: 'Allow IRNet to install apps, then tap Install update.'),
      };
      if (launch == UpdateLaunch.quit) onExitClick();
    } on UpdateCancelled {
      _updateInstall.value = UpdateInstallState.idle;
    } catch (e) {
      debugPrint('Update install failed: $e');
      // A cancel that lands while connecting shows up as the closed client's error.
      _updateInstall.value = download.cancelled
          ? UpdateInstallState.idle
          : UpdateInstallState(UpdateStage.failed,
              message: path == null ? _updateError(e) : 'The installer didn\'t start.');
    } finally {
      if (identical(_updateDownload, download)) _updateDownload = null;
      download.client.close();
    }
  }

  void cancelUpdateInstall() => _updateDownload?.cancel();

  static String _updateError(Object e) {
    if (e is UpdateVerifyException) return 'The download was damaged.';
    if (e is TimeoutException) return 'The download stalled.';
    if (e is UnsupportedError) return 'Install it from the release page.';
    return 'Download failed.';
  }

  /// Hides the banner until a newer release than this one.
  Future<void> dismissUpdate() async {
    final info = _update.valueOrNull;
    if (info == null) return;
    cancelUpdateInstall();
    _updateInstall.value = UpdateInstallState.idle;
    await AppSharedPreferences.setDismissedUpdate(info.version);
    _update.value = null;
  }

  Future<void> setCheckForUpdates(bool on) async {
    await AppSharedPreferences.setCheckForUpdates(on);
    if (on) {
      await checkForUpdate();
    } else {
      _update.value = null;
    }
  }

  /// DNS servers and local interfaces (Connection section), every platform.
  Future<void> _refreshLocalNetwork() async {
    final read = ++_localNetworkReads;
    try {
      final result = await _localNetworkReader.read();
      // A slower, earlier read doesn't replace a later one.
      if (result != null && read == _localNetworkReads) _localNetwork.value = result;
    } catch (e) {
      debugPrint('Local network info failed: $e');
    }
  }

  Future<void> _checkProxySettings() async {
    if (kIsWeb) return;
    unawaited(_refreshLocalNetwork());
    if (!Platform.isWindows) return;
    final proxyResult = await AppCmd.getProxySettings();
    final previous = _effectiveProxy;
    if (proxyResult.proxyEnabled) {
      _proxyServer = proxyResult.proxyServer;
    } else {
      _proxyServer = null;
    }
    // Another VPN app turned the system proxy on or off: no network event.
    if (_effectiveProxy != previous) _onRouteChanged();
  }

  void _checkKerioBalance() async {
    final balance = await KerioUtils.getAccountBalance(client: kerioClient);
    if (balance == null) {
      // Not set up yet, or the server couldn't be reached.
      _kerioBalance.value = KerioBalance.none;
      return;
    }
    var lowBalanceToastCount = await AppSharedPreferences.kerioLowBalanceToastCount;
    var lastToastDate = await AppSharedPreferences.kerioLowBalanceToastDate;

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    if (lastToastDate == null || DateTime.parse(lastToastDate).isBefore(today)) {
      // New day, reset count
      lowBalanceToastCount = 0;
      await AppSharedPreferences.setKerioLowBalanceToastCount(0);
      await AppSharedPreferences.setKerioLowBalanceToastDate(today.toIso8601String());
    }

    if (balance.remaining < 1073741824 && lowBalanceToastCount < 2) {
      _showToast('Less than 1 GB is left in your Kerio account.', title: 'Kerio control', id: 'kerio-low');
      await AppSharedPreferences.setKerioLowBalanceToastCount(lowBalanceToastCount + 1);
      await AppSharedPreferences.setKerioLowBalanceToastDate(today.toIso8601String());
    }

    _kerioBalance.value = balance;
  }

  void _showToast(String message, {String title = 'IRNet', String? id}) {
    AppNotifier.show(title, message, id: id);
  }

  /// The network's state, or null when it can't be told. On Linux without a
  /// system D-Bus, connectivity_plus's check never finishes, and its failure
  /// comes from a future nobody awaits: it goes to this zone, not the call.
  Future<List<ConnectivityResult>?> _connectivityNow() {
    if (_connectivityUnavailable) return Future.value(null);
    final done = Completer<List<ConnectivityResult>?>();
    runZonedGuarded(() async {
      final result = await Connectivity().checkConnectivity();
      if (!done.isCompleted) done.complete(result);
    }, (e, _) {
      _noteConnectivityError(e);
      debugPrint('Could not check the network => $e');
      if (!done.isCompleted) done.complete(null);
    });
    return done.future.timeout(const Duration(seconds: 5), onTimeout: () => null);
  }

  /// Checks failed twice or more in a row. The tray says OFFLINE without a
  /// network, and "Network error" when the quality monitor also sees
  /// nothing get through (or can't tell). While the monitor still gets
  /// through, the line is only slow: the tray keeps the country. Online,
  /// the line is rechecked until a check gets through; offline, the
  /// network's return starts a lookup by itself.
  void _reportNetworkTrouble() async {
    final route = _routes;
    // Unknown counts as not offline.
    final result = await _connectivityNow() ?? const [ConnectivityResult.other];
    // A check got through meanwhile, or the route changed.
    if (route != _routes || _netFailures < 2) return;
    if (result.contains(ConnectivityResult.none)) {
      _setTrayOffline();
      return;
    }
    if (quality.linkDown != false) {
      _trayShowsTrouble = true;
      setSystemTrayStatusToNetworkError();
    } else if (_trayShowsTrouble) {
      // Slow, not down: back to the country (or the globe while unknown).
      _showTrayCountry(_ipLookupResult.valueOrNull);
    }
    _scheduleRecheck();
  }

  void _setTrayOffline() {
    _trayShowsTrouble = true;
    setSystemTrayStatusToOffline();
  }

  void onExitClick() async {
    _recheck?.cancel();
    destroySystemTray();
    _cancelAndroidNotification();
    _stopAndroidService();
    // Persist the last few seconds of quality / usage data, and put the
    // system proxy back (desktop) before the VPN core goes away with us.
    _shieldLifecycle?.dispose();
    shield.dispose();
    _assessment?.cancel();
    _speed?.cancel();
    await Future.wait([
      Future.wait([quality.dispose(), usage.dispose(), if (_devices != null) _devices!.dispose()])
          .timeout(const Duration(seconds: 2), onTimeout: () => []),
      v2ray.dispose().timeout(const Duration(seconds: 8), onTimeout: () {}),
    ]);
    if (Platform.isAndroid) {
      // Also closes the task and the VPN's process.
      try {
        await platform.invokeMethod('exitApp');
        return;
      } catch (e) {
        debugPrint('Native exit failed: $e');
      }
    }
    exit(0);
  }

  void onRefreshButtonClick() async {
    _handleRefresh();
  }

  /// Applies a tray icon setting (country flag, leak status) right away instead
  /// of waiting for the next IP check.
  void onSysTrayIconSettingChanged() {
    _updateCountryTrayIcon();
  }

  @override
  void onSystemTrayRefreshButtonClick() {
    _handleRefresh();
  }

  @override
  void onSystemTrayExitButtonClick() => onExitClick();

  void _handleRefresh() async {
    await _checkProxySettings();
    _checkServices(Duration.zero);
    _loginKerio(false);
    // The Home tile's ping, on its own (no speed test).
    unawaited(speed.checkPing());
    // The lookup checks the line too; Google is pinged only to recheck after
    // a failed check, so one slow moment isn't counted twice.
    _checkIpLocation();
    _checkKerioBalance();
    _verifyLeakedSites();
  }

  void _updateCountryTrayIcon() async {
    final json = _ipLookupResult.valueOrNull;
    // Network trouble stays shown until a check gets through.
    if (json == null || (_trayShowsTrouble && _netFailures >= 2)) {
      return;
    }
    _showTrayCountry(json);
    debugPrint('Country => ${json['country']}');
  }

  /// Shows the country of [json] in the tray, or the globe when it is null.
  void _showTrayCountry(dynamic json) {
    final country = json?['country'];
    final countryCode = json?['countryCode'];
    // The code, not the name: the services may spell the name differently.
    bool isIran = countryCode == 'IR';
    final leaked = _foundALeakedSite || (!kIsWeb && services.leaking);
    var tooltip = country == null ? 'IRNet' : 'IRNet: $country';
    if (leaked) tooltip = '$tooltip (Leaked!)';
    _trayShowsTrouble = false;
    updateIconWhenCountryLoaded(leaked, isIran, countryCode, tooltip);
  }

  void _cancelAndroidNotification() {
    if (!Platform.isAndroid) return;
    try {
      platform.invokeMethod('cancelNotification');
    } on PlatformException catch (e) {
      debugPrint('Failed to cancel notification: $e');
    } on MissingPluginException catch (e) {
      debugPrint('Cancel notification plugin not available: $e');
    }
  }

  void _stopAndroidService() {
    if (!Platform.isAndroid) return;
    try {
      platform.invokeMethod('stopService');
    } on PlatformException catch (e) {
      debugPrint('Failed to stop service: $e');
    } on MissingPluginException catch (e) {
      debugPrint('Stop service plugin not available: $e');
    }
  }
}
