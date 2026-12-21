import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import 'data/app_database.dart';
import 'data/call_quality.dart';
import 'data/path_check.dart';
import 'data/path_history.dart';
import 'data/quality.dart';
import 'data/quality_report.dart';
import 'data/quality_store.dart';
import 'data/shared_preferences.dart';
import 'utils/call_monitor.dart';
import 'utils/call_tester.dart';
import 'utils/path_monitor.dart';
import 'utils/physical_link.dart';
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

/// What Network quality's "Where it breaks" card shows.
class PathState {
  const PathState({
    this.supported = false,
    this.running = false,
    this.paused = false,
    this.linkKnown = false,
    this.link,
    this.check,
    this.viaVpn = false,
    this.vpnName,
    this.tunnelName,
  });

  /// The platform can tie probes to Wi-Fi / Ethernet (not the web or iOS).
  final bool supported;

  /// Probing now (Network quality is on and the card is on screen).
  final bool running;

  /// Held while IRNet is in the background on a phone.
  final bool paused;

  /// The link has been looked up at least once.
  final bool linkKnown;

  /// The Wi-Fi, Ethernet or mobile link under any VPN.
  final PhysicalLink? link;

  /// The hops and the verdict; null until the link is known.
  final PathCheck? check;

  /// A VPN (IRNet's, another app's tunnel) or a proxy carries the traffic.
  final bool viaVpn;

  /// The VPN's name, when known: IRNet's profile, or another app's
  /// service on macOS ("V2Box").
  final String? vpnName;

  /// The tunnel interface another app's VPN uses ("utun4", "wg0").
  final String? tunnelName;

  /// macOS: a system proxy that IRNet's checks don't go through.
  String? get systemProxy => link?.systemProxy;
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
    this.pathBins = const {},
    this.pathCheckable = false,
    this.outages = const [],
  });

  final QualityFilter filter;
  final List<ServerQuality> rows;
  final List<QualityBin> bins;

  /// What "Where it breaks" blamed in each bin, by bin start; a bin without
  /// an entry wasn't checked.
  final Map<int, PathBin> pathBins;

  /// This device can run "Where it breaks" (not iOS or the web), so a bin
  /// without a verdict is one where the card wasn't open.
  final bool pathCheckable;

  /// Complete outages in the range (of the selected row's servers), oldest
  /// first.
  final List<Outage> outages;

  /// The [outages] in numbers.
  OutageSummary get outageSummary => OutageSummary(outages);

  /// The hop "Where it breaks" blamed most often in the range's weak
  /// buckets, as the exported report counts them; null when none was.
  PathHop? get mostBlamed => mostBlamedHop(blameCounts(weakBinsOf(bins), pathBins));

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
  ///
  /// [path] checks the router and the line around any VPN ("Where it
  /// breaks"); [vpnName] names IRNet's own VPN while it's connected.
  QualityBloc({
    String? Function()? proxy,
    String? Function()? udpProxy,
    VoidCallback? onRecovered,
    QualityMonitor? monitor,
    Future<Database> Function()? database,
    CallTester? callTester,
    this.path,
    String? Function()? vpnName,
    DateTime Function()? clock,
  })  : _proxy = proxy,
        _udpProxy = udpProxy,
        _vpnName = vpnName,
        _clock = clock ?? DateTime.now,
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
  final String? Function()? _vpnName;

  /// For the path check's timing (tests use their own).
  final DateTime Function() _clock;

  /// The "Where it breaks" check; null where probes can't be tied to Wi-Fi
  /// / Ethernet (the web, iOS) and in tests that don't need it.
  final PathMonitor? path;

  QualityStore? _store;
  ServerInfo? _server;

  /// When [_server] was last looked up.
  DateTime? _serverAt;
  Timer? _flushTimer;
  Timer? _reloadTimer;
  bool _initialized = false;

  final _live = BehaviorSubject<QualityLive>();
  final _dashboard = BehaviorSubject<QualityDashboard>();
  final _filter = BehaviorSubject<QualityFilter>.seeded(const QualityFilter());
  final _callTest = BehaviorSubject<CallTestState>.seeded(const CallTestState(CallTestStatus.idle));
  final _callTests = BehaviorSubject<List<CallTestEntry>>.seeded(const []);
  late final _path = BehaviorSubject<PathState>(onListen: _onPathWatched, onCancel: _onPathUnwatched);

  /// Keeps the path check running a little after its card leaves the screen,
  /// so switching sections back and forth doesn't start it over.
  Timer? _pathGrace;
  static const pathGrace = Duration(minutes: 1);

  /// Keeps the card's verdict steady while readings hover at a limit.
  final _judge = PathJudge();

  /// Times the card's verdict minute by minute, for the history.
  final _pathRecorder = PathRecorder();

  Stream<QualityLive> get live => _live.stream;

  /// The "Where it breaks" check. It runs only while listened to (and
  /// Network quality is on): its router pings and direct probes aren't
  /// worth sending all day.
  Stream<PathState> get pathState => _path.stream;
  Stream<CallTestState> get callTest => _callTest.stream;

  /// Recent call tests, newest first.
  Stream<List<CallTestEntry>> get callTests => _callTests.stream;
  Stream<QualityDashboard> get dashboard => _dashboard.stream;
  Stream<QualityFilter> get filter => _filter.stream;
  QualityLive? get currentLive => _live.valueOrNull;

  static bool get isSupported => AppDatabase.isSupported;

  /// The monitor's verdict on the line (see [QualityMonitor.linkDown]);
  /// null while monitoring is off, unsupported, asleep or settling.
  bool? get linkDown => monitor.linkDown;


  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    if (!isSupported) {
      _emitLive();
      return;
    }
    monitor.interval = Duration(seconds: await AppSharedPreferences.qualityInterval);
    path?.interval = monitor.interval;
    monitor.changes.listen((_) {
      _emitLive();
      _syncPath();
      _emitPath();
    });
    path?.changes.listen((_) => _emitPath());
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
    _serverAt = _clock();
    monitor.setServer(info.ip);
    _store?.touchServer(info, DateTime.now());
    _emitLive();
    _emitPath();
  }

  void onNetworkChanged() {
    monitor.onNetworkChanged();
    path?.onNetworkChanged();
  }

  /// The system is going to sleep: stop counting and save what we have.
  Future<void> onSleep() async {
    monitor.onSleep();
    path?.onSleep();
    await flush();
  }

  /// The system woke up: results wait until the connection is back.
  void onWake() {
    monitor.onWake();
    path?.onWake();
  }

  /// A phone with IRNet in the background: nobody sees the path check, so
  /// it holds its probes.
  void setBackground(bool background) => path?.paused = background;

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
    path?.setInterval(Duration(seconds: seconds));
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
    _pathRecorder.clear();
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
    final verdicts = _pathRecorder.takePending();
    if (store == null) return;
    try {
      await store.saveWindows(windows);
      await store.savePathMinutes(verdicts);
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
    final pathBins = await store.pathHistory(
      from: from,
      to: to,
      binSeconds: binSeconds,
      utcOffset: now.timeZoneOffset,
      servers: servers,
    );
    final outages = outagesOf(await store.downMinutes(from: from, to: to, servers: servers));
    // The filter may have changed while querying; only publish the latest.
    if (!identical(filter, _filter.value)) return;
    _dashboard.value = QualityDashboard(
      filter: filter,
      rows: rows,
      bins: bins,
      pathBins: pathBins,
      pathCheckable: path != null,
      outages: outages,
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
      pathBins: dashboard.pathBins,
      pathMinutes: await store.pathMinutes(from: dashboard.from, to: dashboard.to),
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

  void _onPathWatched() {
    _pathGrace?.cancel();
    _pathGrace = null;
    _syncPath();
    _emitPath();
  }

  void _onPathUnwatched() {
    _pathGrace?.cancel();
    _pathGrace = null;
    if (path?.isRunning != true) return; // nothing to keep going
    _pathGrace = Timer(pathGrace, () {
      _pathGrace = null;
      _syncPath();
    });
  }

  /// Runs the path check while Network quality runs and the card (or its
  /// grace period) wants it.
  void _syncPath() {
    final path = this.path;
    if (path == null) return;
    final wanted = monitor.isRunning && (_path.hasListener || _pathGrace != null);
    if (wanted && !path.isRunning) path.start();
    if (!wanted && path.isRunning) path.stop();
  }

  /// Judges the path again: for the card while it's on screen, and for the
  /// history while the check runs (its grace minute included).
  void _emitPath() {
    final path = this.path;
    if (path == null) return;
    final watched = _path.hasListener;
    if (!watched && !path.isRunning && !_pathRecorder.isOpen) return;
    final now = _clock();
    final state = buildPathState(now);
    _recordPath(now, state);
    if (watched) _path.value = state;
  }

  /// Credits the verdict shown so far and starts timing [state]'s. While
  /// the check doesn't run or is still measuring, nothing is: those minutes
  /// stay "not checked".
  void _recordPath(DateTime now, PathState state) {
    final check = state.check;
    PathMoment? shown;
    if (state.running && !state.paused && check != null && check.diagnosis.problem != PathProblem.measuring) {
      shown = PathMoment.of(check, local: pathLocalName(state.link));
    }
    // Results come every probe interval; a longer gap is a stall or a sleep.
    _pathRecorder.maxGap = monitor.interval * 2 + const Duration(seconds: 5);
    _pathRecorder.record(now, shown);
  }

  /// The path check as it stands at [now].
  @visibleForTesting
  PathState buildPathState(DateTime now) {
    final path = this.path;
    if (path == null) return const PathState();
    final link = path.link;
    final irnetVpn = _vpnName?.call();
    final tunnel = link != null && link.tunnelInPath ? link.tunnelName : null;
    final viaVpn = _proxy?.call() != null || (link?.tunnelInPath ?? false);
    final vpnName = irnetVpn ?? (link != null && link.tunnelInPath ? link.vpnService : null);
    PathState state({PathCheck? check}) => PathState(
          supported: true,
          running: path.isRunning,
          paused: path.paused,
          linkKnown: path.linkKnown,
          link: link,
          check: check,
          viaVpn: viaVpn,
          vpnName: vpnName,
          tunnelName: irnetVpn == null ? tunnel : null,
        );
    if (!path.isRunning || path.paused || path.asleep || !path.linkKnown) {
      _judge.reset();
      return state();
    }

    final recent = monitor.recentStats(QualityLive.liveWindow);
    final latest = monitor.recentStats(monitor.interval * 4);
    // Network quality's own probes take the VPN's path (or the bare line
    // when there's no VPN).
    final through = monitor.settling ? HopReport.measuring : vpnReport(recent, latest);

    if (link == null) {
      // No Wi-Fi, Ethernet or mobile link found. Offline, unless traffic
      // still flows (then the link just couldn't be read).
      if (through.health == HopHealth.measuring) {
        _judge.reset();
        return state();
      }
      if (!through.works) {
        return state(
            check: _judge.judge(
                now: now,
                hasLink: false,
                router: HopReport.absent,
                abroad: HopReport.absent,
                iran: HopReport.absent));
      }
      const unknown = HopReport(HopHealth.unavailable, note: 'IRNet can\'t find the Wi-Fi or Ethernet connection');
      return state(
          check: _judge.judge(
        now: now,
        hasLink: true,
        router: HopReport.absent,
        abroad: viaVpn ? unknown : through,
        iran: unknown,
        vpn: viaVpn ? through : null,
        vpnName: vpnName,
      ));
    }

    final samples = path.samples;
    var abroad = abroadReport(samples,
        now: now,
        udpUnavailable: path.unavailable(PathProbeKind.abroadUdp),
        tcpUnavailable: path.unavailable(PathProbeKind.abroadTcp));
    var iran = iranReport(samples, now: now, unavailable: path.unavailable(PathProbeKind.iran));
    // The line's own probes came out at the VPN's address: they didn't get
    // around it, so they measure the VPN too. The exit must have been looked
    // up after the VPN came up, or it's the line's own address from before.
    final direct = path.publicAddress;
    final exit = _server;
    final exitAt = _serverAt;
    final changedAt = path.routeChangedAt;
    if (viaVpn &&
        direct != null &&
        exit != null &&
        exitAt != null &&
        (changedAt == null || exitAt.isAfter(changedAt)) &&
        direct.address == exit.ip) {
      final note = 'IRNet\'s checks come out through ${vpnName ?? 'the VPN'}: it doesn\'t let them around it';
      abroad = HopReport(HopHealth.unavailable, note: note);
      iran = HopReport(HopHealth.unavailable, note: note);
    }
    return state(
        check: _judge.judge(
      now: now,
      hasLink: true,
      router: routerReport(samples,
          now: now,
          hasRouter: link.gateway != null,
          answered: path.routerAnswered,
          unavailable: path.unavailable(PathProbeKind.router)),
      abroad: abroad,
      iran: iran,
      vpn: viaVpn ? through : null,
      routerAddress: link.gateway?.address,
      vpnName: vpnName,
    ));
  }

  Future<void> dispose() async {
    _flushTimer?.cancel();
    _reloadTimer?.cancel();
    _pathGrace?.cancel();
    _pathRecorder.record(_clock(), null);
    path?.dispose();
    monitor.stop();
    unawaited(_callMonitor?.stop());
    await flush();
  }
}

/// What joins the device to its router, for short reasons: "the Wi-Fi to the
/// router lost 30% of pings".
String pathLocalName(PhysicalLink? link) => switch (link?.kind) {
      LinkKind.wifi => 'Wi-Fi',
      LinkKind.ethernet => 'LAN',
      _ => 'local network',
    };
