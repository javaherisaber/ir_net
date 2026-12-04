import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../data/path_check.dart';
import 'path_probes.dart';
import 'physical_link.dart';
import 'quality_probes.dart';

/// A probe that can't run here; says why on every call.
class UnavailableProber implements RttProber {
  const UnavailableProber(this.reason);
  final String reason;

  @override
  Future<double?> probe() => Future.error(ProbeUnavailable(reason));

  @override
  void reset() {}

  @override
  void close() {}
}

/// The probes of the path check for one physical link.
class PathProbes {
  PathProbes({
    required this.router,
    required this.abroadUdp,
    required this.abroadTcp,
    required this.iran,
    this.publicAddress,
  });

  final RttProber router;
  final RttProber abroadUdp;
  final RttProber abroadTcp;
  final RttProber iran;

  /// The public address the line's own probes come out from, as STUN saw
  /// it: the VPN's would mean they didn't get around it.
  final InternetAddress? Function()? publicAddress;

  /// The real probes over [link] on [os] (`Platform.operatingSystem`).
  factory PathProbes.forLink(PhysicalLink link, {String? os}) {
    os ??= Platform.operatingSystem;
    final binding = LinkBinding(link, os: os);
    final resolver = DirectResolver(socket: binding.udp);
    final stun = StunProber(bindSocket: binding.udp, lookup: resolver.lookup);
    final TcpConnect? connect = os == 'android'
        ? androidTcpConnect(link)
        : (binding.tcpBypassesVpn ? binding.tcpConnect : null);
    return PathProbes(
      router: RouterPinger(link),
      abroadUdp: stun,
      abroadTcp: connect == null
          ? const UnavailableProber('TCP checks can\'t go around the VPN on Linux')
          : TcpConnectProber(connect: connect, lookup: resolver.lookup),
      iran: IranProber(resolver),
      publicAddress: () => stun.mappedAddress,
    );
  }

  void close() {
    router.close();
    abroadUdp.close();
    abroadTcp.close();
    iran.close();
  }
}

/// Watches the path piece by piece, next to Network quality's own probes
/// (which go wherever the system sends traffic, VPN included): the router,
/// and the line abroad and to Iran from sockets tied to Wi-Fi / Ethernet,
/// so they skip any VPN, IRNet's or another app's.
///
/// Every tick pings the router and sends a STUN probe; every [tcpEvery]-th a
/// TCP handshake too, and every [iranEvery]-th (every [tcpEvery]-th while
/// nothing abroad answers) a DNS query inside Iran. The link is re-read
/// every [refreshEvery] and after network changes, since another app's VPN
/// can come and go at any time.
class PathMonitor {
  PathMonitor({
    Future<PhysicalLink?> Function()? readLink,
    PathProbes Function(PhysicalLink link)? probesFor,
    this.interval = const Duration(seconds: 2),
    this.tcpEvery = 5,
    this.iranEvery = 30,
    Duration? refreshEvery,
    DateTime Function()? clock,
  })  : _readLink = readLink ?? PhysicalLinkReader().read,
        _probesFor = probesFor ?? PathProbes.forLink,
        // PowerShell takes a while to start: fewer reads on Windows.
        refreshEvery = refreshEvery ??
            (!kIsWeb && Platform.isWindows ? const Duration(minutes: 2) : const Duration(seconds: 30)),
        _clock = clock ?? DateTime.now;

  final Future<PhysicalLink?> Function() _readLink;
  final PathProbes Function(PhysicalLink link) _probesFor;
  Duration interval;
  final int tcpEvery;
  final int iranEvery;
  final Duration refreshEvery;
  final DateTime Function() _clock;

  /// Raw samples kept for the stats.
  static const retention = Duration(minutes: 5);

  /// A gap between ticks this much longer than usual means the process was
  /// suspended (the system slept).
  static const _suspendGap = Duration(seconds: 30);

  PhysicalLink? _link;
  bool _linkKnown = false;
  DateTime? _linkReadAt;
  bool _refreshDue = true;
  Future<void>? _refreshing;
  PathProbes? _probes;
  bool _routerAnswered = false;
  DateTime? _routeChangedAt;

  Timer? _timer;
  int _tick = 0;

  /// Bumped whenever results in flight no longer apply (new link, sleep).
  int _epoch = 0;
  bool _asleep = false;
  bool _paused = false;
  DateTime? _lastTickAt;
  final _busy = <PathProbeKind>{};
  final _unavailable = <PathProbeKind, String>{};
  final _samples = <PathSample>[];
  final _changes = StreamController<void>.broadcast();

  /// Fires after every probe result and link change.
  Stream<void> get changes => _changes.stream;
  bool get isRunning => _timer != null;

  /// Probes are held (a phone with IRNet in the background).
  bool get paused => _paused;

  /// The system is asleep: what was measured is old news.
  bool get asleep => _asleep;
  PhysicalLink? get link => _link;

  /// The link has been looked up at least once.
  bool get linkKnown => _linkKnown;

  /// The router answered at least once on this link.
  bool get routerAnswered => _routerAnswered;

  /// When the link last changed or a VPN came or went in front of it.
  DateTime? get routeChangedAt => _routeChangedAt;
  List<PathSample> get samples => List.unmodifiable(_samples);

  /// Why [kind] can't be measured, while it can't.
  String? unavailable(PathProbeKind kind) => _unavailable[kind];
  InternetAddress? get publicAddress => _probes?.publicAddress?.call();

  void start() {
    if (_timer != null) return;
    _lastTickAt = null;
    _timer = Timer.periodic(interval, (_) => runTick());
    unawaited(runTick());
    _notify();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _epoch++;
    _notify();
  }

  void setInterval(Duration value) {
    if (value == interval) return;
    interval = value;
    if (isRunning) {
      stop();
      start();
    }
  }

  set paused(bool value) {
    if (value == _paused) return;
    _paused = value;
    if (value) {
      _epoch++;
    } else {
      // Back in front: what was measured before is old news.
      _clearSamples();
      _refreshDue = true;
    }
    _notify();
  }

  /// The network (or a VPN) changed: re-read the link on the next tick.
  void onNetworkChanged() => _refreshDue = true;

  void onSleep() {
    _asleep = true;
    _epoch++;
    _notify();
  }

  void onWake() {
    _asleep = false;
    _clearSamples();
    _refreshDue = true;
    _notify();
  }

  /// One round of probes. Public so tests can drive it without timers.
  Future<void> runTick() async {
    if (_asleep || _paused) return;
    final now = _clock();
    final last = _lastTickAt;
    if (last != null && now.difference(last) > interval + _suspendGap) {
      // Suspended without a sleep notification: start over.
      _clearSamples();
      _refreshDue = true;
    }
    _lastTickAt = now;
    final readAt = _linkReadAt;
    if (_refreshDue || readAt == null || now.difference(readAt) >= refreshEvery) await refreshLink();
    final link = _link;
    final probes = _probes;
    if (link == null || probes == null) {
      _notify();
      return;
    }
    final epoch = _epoch;
    final tick = _tick++;
    final abroadFailing = _trailingFailures(PathProbeKind.abroadUdp) >= 3;
    await Future.wait([
      if (link.gateway != null) _probe(PathProbeKind.router, probes.router, now, epoch),
      _probe(PathProbeKind.abroadUdp, probes.abroadUdp, now, epoch),
      if (tick % tcpEvery == 0) _probe(PathProbeKind.abroadTcp, probes.abroadTcp, now, epoch),
      if (tick % iranEvery == 0 || (abroadFailing && tick % tcpEvery == 0))
        _probe(PathProbeKind.iran, probes.iran, now, epoch),
    ]);
    _trim();
    _notify();
  }

  /// Reads the link again; a new interface, address or router starts over.
  Future<void> refreshLink() => _refreshing ??= _refresh().whenComplete(() => _refreshing = null);

  Future<void> _refresh() async {
    final link = await _readLink();
    _linkKnown = true;
    _linkReadAt = _clock();
    _refreshDue = false;
    if (link == null) {
      if (_link != null || _probes != null) _switchTo(null);
      return;
    }
    if (link.sameRoute(_link)) {
      // Same route; only the VPN around it may have changed. Linux's TCP
      // check depends on that, so the probes are rebuilt (samples stay).
      if (link.tunnelInPath != _link!.tunnelInPath) {
        _probes?.close();
        _probes = _probesFor(link);
        _routeChangedAt = _clock();
      }
      _link = link;
      return;
    }
    _switchTo(link);
  }

  void _switchTo(PhysicalLink? link) {
    _probes?.close();
    _probes = link == null ? null : _probesFor(link);
    _link = link;
    _routerAnswered = false;
    _routeChangedAt = _clock();
    _clearSamples();
  }

  void _clearSamples() {
    _epoch++;
    _samples.clear();
    _unavailable.clear();
  }

  Future<void> _probe(PathProbeKind kind, RttProber prober, DateTime sentAt, int epoch) async {
    if (!_busy.add(kind)) return; // the previous one is still out
    try {
      final rtt = await prober.probe();
      if (epoch != _epoch) return;
      _unavailable.remove(kind);
      _samples.add(PathSample(sentAt, kind, rtt));
      if (kind == PathProbeKind.router && rtt != null) _routerAnswered = true;
    } on ProbeUnavailable catch (e) {
      if (epoch == _epoch) _unavailable[kind] = e.message;
    } catch (e) {
      if (epoch == _epoch) _unavailable[kind] = '$e';
    } finally {
      _busy.remove(kind);
    }
  }

  int _trailingFailures(PathProbeKind kind) {
    var n = 0;
    for (final s in _samples.reversed) {
      if (s.kind != kind) continue;
      if (s.ok) break;
      n++;
    }
    return n;
  }

  void _trim() {
    final cutoff = _clock().subtract(retention);
    _samples.removeWhere((s) => s.time.isBefore(cutoff));
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  void dispose() {
    stop();
    _probes?.close();
    _probes = null;
    _changes.close();
  }
}
