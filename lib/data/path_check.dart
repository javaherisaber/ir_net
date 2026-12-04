/// Network quality's "Where it breaks" check: what the router, the line
/// around any VPN and the VPN itself did lately, and which one is to blame
/// when the connection is down or poor.
library;

import 'quality.dart';

/// What one path probe measures.
enum PathProbeKind {
  /// A ping to the router (the Wi-Fi / Ethernet default gateway).
  router,

  /// STUN over UDP to servers abroad, from a socket tied to Wi-Fi / Ethernet
  /// so that it skips any VPN.
  abroadUdp,

  /// A TCP handshake with HTTPS servers abroad, tied to Wi-Fi / Ethernet the
  /// same way. One round trip, and no VPN can answer it early.
  abroadTcp,

  /// A DNS query to resolvers inside Iran, tied to Wi-Fi / Ethernet.
  iran,
}

/// One path probe outcome.
class PathSample {
  const PathSample(this.time, this.kind, this.rtt);

  final DateTime time;
  final PathProbeKind kind;

  /// Round trip in milliseconds, or null when nothing came back in time.
  final double? rtt;

  bool get ok => rtt != null;
}

enum HopHealth {
  /// Too few probes for a verdict yet.
  measuring,
  ok,

  /// Working, but losing packets, slow or jittery.
  weak,
  down,

  /// The router never answered a ping: many routers just ignore pings, so
  /// this alone blames nothing.
  silent,

  /// Can't be measured here; [HopReport.note] says why.
  unavailable,

  /// Not part of this connection: no router on mobile data, no VPN.
  absent,
}

/// What one hop of the path did over the last minute.
class HopReport {
  const HopReport(
    this.health, {
    this.rtt,
    this.loss,
    this.jitter,
    this.sent = 0,
    this.received = 0,
    this.note,
  });

  final HopHealth health;

  /// Average round trip, ms.
  final double? rtt;

  /// Share of probes without a reply, 0–100.
  final double? loss;

  /// Mean difference between consecutive replies, ms.
  final double? jitter;
  final int sent;
  final int received;

  /// Why it can't be measured, or what else is worth knowing about it.
  final String? note;

  static const absent = HopReport(HopHealth.absent);
  static const measuring = HopReport(HopHealth.measuring);

  bool get isDown => health == HopHealth.down;

  /// Answering (well or not).
  bool get works => health == HopHealth.ok || health == HopHealth.weak;

  HopReport withHealth(HopHealth value, {String? note}) => HopReport(value,
      rtt: rtt, loss: loss, jitter: jitter, sent: sent, received: received, note: note ?? this.note);
}

/// Stats over the last minute decide "weak"; failures decide "down".
const pathWindow = Duration(minutes: 1);

/// Probes failing in a row for at least this long make a hop "down".
const pathDownAfter = Duration(seconds: 10);

/// Router limits: a healthy Wi-Fi or Ethernet hop is a few milliseconds.
const routerWeakLoss = 3.0;
const routerWeakRtt = 50.0;
const routerWeakJitter = 30.0;

/// Loss that makes the line or the VPN "weak" (calls and games suffer).
const weakLoss = 3.0;

/// Losing packets, slow or jittery, by the dashboard's own limits.
bool _weak(double? loss, double? rtt, double? jitter) =>
    (loss ?? 0) >= weakLoss ||
    QualityMetric.ping.rate(rtt) == MetricRating.poor ||
    QualityMetric.jitter.rate(jitter) == MetricRating.poor;

/// Enough probes to call a hop weak rather than unlucky: loss over 10 of
/// them, latency and jitter over 5 replies.
bool _weakProven(double? loss, double? rtt, double? jitter, {required int sent, required int received}) =>
    (sent >= 10 && (loss ?? 0) >= weakLoss) ||
    (received >= 5 &&
        (QualityMetric.ping.rate(rtt) == MetricRating.poor || QualityMetric.jitter.rate(jitter) == MetricRating.poor));

/// Readings that hover at a limit mustn't flip a hop between weak and fine:
/// a weak hop stays weak until its numbers drop this far under the limits
/// (40 ms of jitter for the line, 24 ms for the router).
const weakRelease = 0.8;

/// A new weak-or-fine verdict must hold this long before it replaces the one
/// shown ([PathJudge]). Outages, measuring and the like show at once.
const verdictHold = Duration(seconds: 10);

/// What the VPN must add on top of the line, in what makes the path through
/// it weak, to be the one to blame. Less, and the weakness comes from under
/// it: the VPN can't do better than its line.
const vpnBlameLoss = 3.0; // percentage points
const vpnBlameRtt = 150.0;
const vpnBlameJitter = 30.0;

/// The router's share of the line's loss, delay or jitter (whichever makes
/// the path weak) that blames the Wi-Fi or local network rather than the line.
const localBlameShare = 0.5;

enum _Metric { loss, rtt, jitter }

double? _metric(HopReport r, _Metric m) => switch (m) {
      _Metric.loss => r.loss,
      _Metric.rtt => r.rtt,
      _Metric.jitter => r.jitter,
    };

/// Loss (%), delay and jitter (ms) at which a hop is weak.
typedef _Limits = ({double loss, double rtt, double jitter});

const _Limits _routerLimits = (loss: routerWeakLoss, rtt: routerWeakRtt, jitter: routerWeakJitter);

/// The line and the VPN: [weakLoss], and the dashboard's "poor" delay and
/// jitter.
final _Limits _pathLimits =
    (loss: weakLoss, rtt: QualityMetric.ping.fairLimit, jitter: QualityMetric.jitter.fairLimit);

double _limit(_Limits limits, _Metric m) => switch (m) {
      _Metric.loss => limits.loss,
      _Metric.rtt => limits.rtt,
      _Metric.jitter => limits.jitter,
    };

/// What [r] is at or over [limits] in (times [scale]), with enough probes
/// behind it: loss over [minSent] probes, delay and jitter over [minReceived]
/// replies.
Set<_Metric> _over(HopReport r, _Limits limits, {double scale = 1, int minSent = 10, int minReceived = 5}) => {
      for (final m in _Metric.values)
        if ((m == _Metric.loss ? r.sent >= minSent : r.received >= minReceived) &&
            (_metric(r, m) ?? 0) >= _limit(limits, m) * scale)
          m,
    };

double _vpnBlame(_Metric m) => switch (m) {
      _Metric.loss => vpnBlameLoss,
      _Metric.rtt => vpnBlameRtt,
      _Metric.jitter => vpnBlameJitter,
    };

/// What [vpn] adds on top of [line] in [m] (negative when it does better).
double _added(HopReport vpn, HopReport line, _Metric m) => (_metric(vpn, m) ?? 0) - (_metric(line, m) ?? 0);

SeriesStats _series(Iterable<PathSample> samples) {
  final stats = SeriesStats();
  double? previous;
  for (final s in samples) {
    if (s.rtt == null) {
      stats.addLost();
    } else {
      stats.addReply(s.rtt!, previous: previous);
      previous = s.rtt;
    }
  }
  return stats;
}

List<PathSample> _recent(Iterable<PathSample> samples, PathProbeKind kind, DateTime now, Duration window) {
  final since = now.subtract(window);
  return [
    for (final s in samples)
      if (s.kind == kind && !s.time.isBefore(since)) s,
  ]..sort((a, b) => a.time.compareTo(b.time));
}

/// Failing now: at least [minFailures] probes failed in a row and none got
/// through for [pathDownAfter].
bool _failing(List<PathSample> sorted, DateTime now, {int minFailures = 3}) {
  var trailing = 0;
  DateTime? lastOk;
  for (final s in sorted.reversed) {
    if (s.ok) {
      lastOk = s.time;
      break;
    }
    trailing++;
  }
  if (trailing < minFailures) return false;
  return lastOk == null || now.difference(lastOk) >= pathDownAfter;
}

HopReport _report(HopHealth health, SeriesStats stats, {String? note}) => HopReport(
      health,
      rtt: stats.avgRtt,
      loss: stats.lossPercent,
      jitter: stats.jitter,
      sent: stats.sent,
      received: stats.received,
      note: note,
    );

/// The router hop. [answered]: the router replied at least once on this
/// connection, so failing now is an outage rather than a router that ignores
/// pings.
HopReport routerReport(
  Iterable<PathSample> samples, {
  required DateTime now,
  required bool hasRouter,
  required bool answered,
  String? unavailable,
}) {
  if (!hasRouter) return HopReport.absent;
  if (unavailable != null) return HopReport(HopHealth.unavailable, note: unavailable);
  final recent = _recent(samples, PathProbeKind.router, now, pathWindow);
  final stats = _series(recent);
  if (_failing(recent, now)) return _report(answered ? HopHealth.down : HopHealth.silent, stats);
  if (stats.received == 0 && !answered) {
    return _report(stats.sent < 3 ? HopHealth.measuring : HopHealth.silent, stats);
  }
  if (stats.sent < 3) return _report(HopHealth.measuring, stats);
  final weak = (stats.sent >= 10 && (stats.lossPercent ?? 0) >= routerWeakLoss) ||
      (stats.avgRtt ?? 0) >= routerWeakRtt ||
      (stats.jitter ?? 0) >= routerWeakJitter;
  return _report(weak ? HopHealth.weak : HopHealth.ok, stats);
}

/// The line abroad, around any VPN: STUN (UDP) every probe, a TCP handshake
/// now and then. Down only when both fail, so a line that blocks UDP abroad
/// but carries TCP isn't "down".
HopReport abroadReport(
  Iterable<PathSample> samples, {
  required DateTime now,
  String? udpUnavailable,
  String? tcpUnavailable,
}) {
  if (udpUnavailable != null && tcpUnavailable != null) {
    return HopReport(HopHealth.unavailable, note: udpUnavailable);
  }
  final udp = _recent(samples, PathProbeKind.abroadUdp, now, pathWindow);
  final tcp = _recent(samples, PathProbeKind.abroadTcp, now, pathWindow);
  final udpStats = _series(udp);
  final tcpStats = _series(tcp);
  final udpFailing = udpUnavailable != null || _failing(udp, now);
  // TCP runs a few times a minute: its latest attempt decides.
  final tcpFailing = tcpUnavailable != null || (tcp.isNotEmpty && !tcp.last.ok);
  final udpBlocked = udpStats.sent >= 5 && udpStats.received == 0 && tcpStats.received > 0;
  final primary = udpStats.received > 0 ? udpStats : tcpStats;
  final loss = udpStats.sent > 0 && !udpBlocked && udpUnavailable == null ? udpStats.lossPercent : tcpStats.lossPercent;
  String? note;
  if (udpBlocked) {
    note = 'UDP abroad doesn\'t get through; TCP does';
  } else if (udpUnavailable != null) {
    note = udpUnavailable;
  }
  HopReport build(HopHealth health) => HopReport(health,
      rtt: primary.avgRtt,
      loss: loss,
      jitter: primary.jitter,
      sent: udpStats.sent + tcpStats.sent,
      received: udpStats.received + tcpStats.received,
      note: note);
  // UDP alone can't tell an outage from UDP being blocked: TCP decides.
  if (udpFailing && tcpFailing) return build(HopHealth.down);
  if (udpStats.sent + tcpStats.sent < 3) return build(HopHealth.measuring);
  if (udpFailing && tcp.isEmpty) return build(HopHealth.measuring);
  if (!_weak(loss, primary.avgRtt, primary.jitter)) return build(HopHealth.ok);
  final proven = _weakProven(loss, primary.avgRtt, primary.jitter,
      sent: udpStats.sent + tcpStats.sent, received: udpStats.received + tcpStats.received);
  return build(proven ? HopHealth.weak : HopHealth.measuring);
}

/// Iranian sites: a DNS query to resolvers inside Iran now and then, more
/// often while nothing abroad answers.
HopReport iranReport(Iterable<PathSample> samples, {required DateTime now, String? unavailable}) {
  if (unavailable != null) return HopReport(HopHealth.unavailable, note: unavailable);
  final recent = _recent(samples, PathProbeKind.iran, now, const Duration(minutes: 3));
  if (recent.isEmpty) return HopReport.measuring;
  final stats = _series(recent);
  final last = recent.last;
  if (!last.ok && _failing(recent, now, minFailures: 2)) return _report(HopHealth.down, stats);
  if (!last.ok) return _report(HopHealth.measuring, stats);
  return HopReport(HopHealth.ok,
      rtt: last.rtt, loss: stats.lossPercent, sent: stats.sent, received: stats.received);
}

/// The path through the VPN, from Network quality's own probes: [recent] over
/// the live window, [latest] over the last few ticks. Called weak only once
/// the live card grades it too ([QualityStats.conclusive]).
HopReport vpnReport(QualityStats recent, QualityStats latest) {
  final s = recent.primary;
  final r = HopReport(HopHealth.ok,
      rtt: recent.latency,
      loss: recent.lossPercent,
      jitter: recent.jitter,
      sent: s.sent,
      received: s.received);
  if (latest.ticks >= 3 && latest.downTicks == latest.ticks) return r.withHealth(HopHealth.down);
  if (s.sent < 3) return r.withHealth(HopHealth.measuring);
  if (!_weak(r.loss, r.rtt, r.jitter)) return r;
  return r.withHealth(recent.conclusive ? HopHealth.weak : HopHealth.measuring);
}

/// The hops a verdict can blame.
enum PathHop { router, line, vpn }

extension PathHopLabel on PathHop {
  /// "Router", "Line", "VPN".
  String get label => switch (this) {
        PathHop.router => 'Router',
        PathHop.line => 'Line',
        PathHop.vpn => 'VPN',
      };

  /// What the hop is: "Wi-Fi / LAN", "internet line abroad", "VPN".
  String get detail => switch (this) {
        PathHop.router => 'Wi-Fi / LAN',
        PathHop.line => 'internet line abroad',
        PathHop.vpn => 'the VPN itself',
      };
}

enum PathProblem {
  measuring,

  /// No Wi-Fi, Ethernet or mobile connection at all.
  offline,

  /// The router stopped answering.
  local,

  /// Neither the router (which never answered pings) nor the internet answer.
  nothingAnswers,

  /// The router answers, nothing past it does.
  line,

  /// Iranian sites answer, nothing abroad does.
  international,

  /// The line works, the VPN doesn't.
  vpn,

  /// The way to the router accounts for much of a weak line (or of a weak
  /// path through a VPN that adds little).
  localWeak,

  /// The line past the router is the weak part: its own numbers, or under a
  /// VPN that adds little to them.
  lineWeak,

  /// The VPN adds enough on top of its line to be the weak part.
  vpnWeak,

  /// IRNet's checks can't go around this VPN.
  cantBypass,
  fine,
}

/// How a verdict is shown.
enum PathLevel { measuring, good, info, warn, bad }

class PathDiagnosis {
  const PathDiagnosis(this.problem, this.level, this.title, this.detail, {this.blame});

  final PathProblem problem;
  final PathLevel level;
  final String title;
  final String detail;

  /// The hop the verdict points at, if any.
  final PathHop? blame;
}

String _ms(double? v) => v == null ? '—' : (v < 10 ? '${v.toStringAsFixed(1)} ms' : '${v.round()} ms');

String _pct(double? v) {
  if (v == null) return '—';
  if (v > 0 && v < 0.1) return '<0.1%';
  return v < 10 ? '${v.toStringAsFixed(1)}%' : '${v.round()}%';
}

String _numbers(HopReport hop) => [
      _ms(hop.rtt),
      '${_pct(hop.loss)} loss',
      if (hop.jitter != null) '${_ms(hop.jitter)} jitter',
    ].join(', ');

/// What [vpn] adds on top of [line]: "31 ms, 0.0% loss and 18 ms jitter".
String _adds(HopReport vpn, HopReport line) {
  String part(_Metric m, String Function(double) format) {
    final v = _added(vpn, line, m);
    return format(v < 0 ? 0 : v);
  }

  return '${part(_Metric.rtt, _ms)}, ${part(_Metric.loss, _pct)} loss and ${part(_Metric.jitter, _ms)} jitter';
}

/// The judgement calls behind a verdict. Each check starts from the last
/// one's, so readings at a limit don't flip it ([weakRelease]).
class PathCalls {
  const PathCalls({
    this.router = false,
    this.line = false,
    this.vpn = false,
    this.blameVpn = false,
    this.local = false,
  });

  static const none = PathCalls();

  /// The router's own pings are weak.
  final bool router;

  /// The line's own numbers are weak.
  final bool line;

  /// The path through the VPN is weak.
  final bool vpn;

  /// The VPN itself is to blame for that: it adds enough on top of the line,
  /// or the line can't be checked to compare.
  final bool blameVpn;

  /// The way to the router accounts for much of what's weak under the VPN:
  /// the Wi-Fi or local network is to blame rather than the line.
  final bool local;

  /// Something under the VPN (the line, or the Wi-Fi before it) is weak.
  bool get below => line || (vpn && !blameVpn);
}

/// The hops after reconciling them with each other, and the verdict.
class PathCheck {
  const PathCheck({
    required this.router,
    required this.line,
    required this.iran,
    required this.vpn,
    required this.diagnosis,
    this.calls = PathCalls.none,
  });

  final HopReport router;

  /// The line abroad, around any VPN.
  final HopReport line;
  final HopReport iran;

  /// Null when no VPN (or proxy) is in the path.
  final HopReport? vpn;
  final PathDiagnosis diagnosis;

  /// The calls behind [diagnosis], which the next check starts from.
  final PathCalls calls;
}

/// Reconciles the hops (traffic that flows proves the router forwards it,
/// whatever its pings say) and decides which one is to blame, closest to the
/// device first. [vpn] is null when no VPN (or proxy) is in the path.
/// [routerAddress] and [vpnName] only shape the wording. [previous]: the
/// last check's calls, so that a weak hop stays weak until clearly better.
/// [PathJudge] also holds the verdict on screen steady.
PathCheck checkPath({
  required bool hasLink,
  required HopReport router,
  required HopReport abroad,
  required HopReport iran,
  HopReport? vpn,
  String? routerAddress,
  String? vpnName,
  PathCalls previous = PathCalls.none,
}) {
  final hops = _reconcile(router: router, abroad: abroad, iran: iran, vpn: vpn);
  return _build(
      hasLink: hasLink, hops: hops, calls: _decide(hops, previous), routerAddress: routerAddress, vpnName: vpnName);
}

typedef _Hops = ({HopReport router, HopReport line, HopReport iran, HopReport? vpn});

_Hops _reconcile({required HopReport router, required HopReport abroad, required HopReport iran, HopReport? vpn}) {
  final vpnWorks = vpn?.works ?? false;
  final flows = abroad.works || iran.works || vpnWorks;
  var r = router;
  if (r.health == HopHealth.down && flows) {
    // Routers often stop answering pings (or answer them last) while they
    // forward traffic just fine.
    r = r.withHealth(HopHealth.silent, note: 'Stopped answering pings, but traffic gets through');
  }
  var line = abroad;
  if (abroad.isDown && iran.isDown && vpnWorks) {
    // The VPN gets out over this very line: the probes tied to Wi-Fi /
    // Ethernet are what fails, not the line.
    line = const HopReport(HopHealth.unavailable,
        note: 'Probes tied to Wi-Fi / Ethernet get no answers while the VPN works');
  }
  return (router: r, line: line, iran: iran, vpn: vpn);
}

/// Which hops are weak and which one that's down to. Each hop is judged by
/// what it adds to the one under it: what the router loses or delays, the
/// line and the VPN do too, and the VPN can't do better than its line.
PathCalls _decide(_Hops hops, PathCalls previous) {
  final router = hops.router;
  final line = hops.line;
  final vpn = hops.vpn;
  double scale(bool was) => was ? weakRelease : 1;
  // Weak at the limits (the reports decide that); still weak, once weak,
  // until clearly under them.
  bool stays(HopReport r, bool was, _Limits limits, {int minReceived = 5}) =>
      was && r.health == HopHealth.ok && _over(r, limits, scale: weakRelease, minReceived: minReceived).isNotEmpty;

  final routerWeak = router.health == HopHealth.weak || stays(router, previous.router, _routerLimits, minReceived: 3);
  final lineWeak = line.health == HopHealth.weak || stays(line, previous.line, _pathLimits);
  final vpnWeak = vpn != null && (vpn.health == HopHealth.weak || stays(vpn, previous.vpn, _pathLimits));

  // The VPN is to blame for what it adds on top of the line in what makes
  // the path through it weak, not for what the line brings.
  var blameVpn = false;
  if (vpnWeak) {
    if (!line.works) {
      blameVpn = true; // nothing to compare with
    } else {
      final what = _over(vpn, _pathLimits, scale: scale(previous.vpn));
      final need = scale(previous.blameVpn);
      blameVpn = what.isEmpty || what.any((m) => _added(vpn, line, m) >= _vpnBlame(m) * need);
    }
  }

  // Weak under the VPN: the Wi-Fi or local network when the way to the
  // router accounts for much of it, the line past the router otherwise.
  final below = lineWeak || (vpnWeak && !blameVpn);
  var local = false;
  if (below && router.works) {
    final what = lineWeak
        ? _over(line, _pathLimits, scale: scale(previous.line))
        : _over(vpn!, _pathLimits, scale: scale(previous.vpn));
    if (what.isEmpty) {
      local = routerWeak; // no numbers to compare: the router's own limits
    } else {
      final need = localBlameShare * scale(previous.local);
      local = what.any((m) {
        final total = _metric(line, m);
        final mine = _metric(router, m);
        final enough = m == _Metric.loss ? router.sent >= 10 : router.received >= 3;
        return enough && total != null && total > 0 && mine != null && mine / total >= need;
      });
    }
  }
  return PathCalls(router: routerWeak, line: lineWeak, vpn: vpnWeak, blameVpn: blameVpn, local: local);
}

/// The hops as shown, after [calls], and the verdict. [calls] are first
/// fitted to the hops: none for a hop that isn't measured.
PathCheck _build({
  required bool hasLink,
  required _Hops hops,
  required PathCalls calls,
  String? routerAddress,
  String? vpnName,
}) {
  var router = hops.router;
  var line = hops.line;
  var vpn = hops.vpn;
  final vpnWorks = vpn?.works ?? false;
  calls = PathCalls(
    router: calls.router && router.works,
    line: calls.line && line.works,
    vpn: calls.vpn && vpnWorks,
    blameVpn: calls.blameVpn || !line.works,
    local: calls.local && router.works,
  );
  if (router.works) {
    // A router whose pings are poor while everything past it is fine just
    // answers pings last.
    final weak = calls.local || (calls.below && calls.router);
    router = router.withHealth(weak ? HopHealth.weak : HopHealth.ok,
        note: !weak && calls.router ? 'Poor at answering pings; traffic is fine' : null);
  }
  if (line.works) {
    line = line.withHealth(calls.line || (calls.below && !calls.local) ? HopHealth.weak : HopHealth.ok);
  }
  if (vpn != null && vpnWorks) vpn = vpn.withHealth(calls.vpn ? HopHealth.weak : HopHealth.ok);
  return PathCheck(
    router: router,
    line: line,
    iran: hops.iran,
    vpn: vpn,
    calls: calls,
    diagnosis: _diagnose(
      hasLink: hasLink,
      router: router,
      line: line,
      iran: hops.iran,
      vpn: vpn,
      calls: calls,
      routerAddress: routerAddress,
      vpnName: vpnName,
    ),
  );
}

/// Verdicts that readings at a limit can flip between.
const _steadyProblems = {
  PathProblem.fine,
  PathProblem.localWeak,
  PathProblem.lineWeak,
  PathProblem.vpnWeak,
  PathProblem.cantBypass,
};

(PathProblem, PathHop?) _key(PathCheck c) => (c.diagnosis.problem, c.diagnosis.blame);

/// Which hops are measured: the same calls only mean the same on the same.
(bool, bool, bool?) _shape(PathCheck c) => (c.router.works, c.line.works, c.vpn?.works);

/// Keeps the verdict on screen steady. A new weak-or-fine verdict replaces
/// the one shown only once it has held for [hold]; until then the hops are
/// judged as before, with fresh numbers. Outages, measuring and the like
/// show at once.
class PathJudge {
  PathJudge({this.hold = verdictHold});

  final Duration hold;
  PathCheck? _shown;
  ({(PathProblem, PathHop?) key, DateTime since})? _pending;

  /// Starts over, as for a check that stopped.
  void reset() {
    _shown = null;
    _pending = null;
  }

  /// The check to show at [now]; the rest as for [checkPath].
  PathCheck judge({
    required DateTime now,
    required bool hasLink,
    required HopReport router,
    required HopReport abroad,
    required HopReport iran,
    HopReport? vpn,
    String? routerAddress,
    String? vpnName,
  }) {
    final hops = _reconcile(router: router, abroad: abroad, iran: iran, vpn: vpn);
    PathCheck build(PathCalls calls) =>
        _build(hasLink: hasLink, hops: hops, calls: calls, routerAddress: routerAddress, vpnName: vpnName);
    final shown = _shown;
    final candidate = build(_decide(hops, shown?.calls ?? PathCalls.none));
    final key = _key(candidate);
    if (shown == null ||
        key == _key(shown) ||
        !_steadyProblems.contains(shown.diagnosis.problem) ||
        !_steadyProblems.contains(candidate.diagnosis.problem) ||
        _shape(shown) != _shape(candidate)) {
      _pending = null;
      return _shown = candidate;
    }
    final pending = _pending?.key == key ? _pending! : (key: key, since: now);
    _pending = pending;
    if (now.difference(pending.since) >= hold) {
      _pending = null;
      return _shown = candidate;
    }
    return _shown = build(shown.calls);
  }
}

PathDiagnosis _diagnose({
  required bool hasLink,
  required HopReport router,
  required HopReport line,
  required HopReport iran,
  HopReport? vpn,
  PathCalls calls = PathCalls.none,
  String? routerAddress,
  String? vpnName,
}) {
  if (!hasLink) {
    return const PathDiagnosis(PathProblem.offline, PathLevel.bad, 'No network connection',
        'IRNet doesn\'t see a Wi-Fi, Ethernet or mobile data connection.');
  }
  final viaVpn = vpn != null;
  final vpnWorks = vpn?.works ?? false;
  final theVpn = vpnName ?? 'the VPN';
  final theRouter = routerAddress == null ? 'The router' : 'The router ($routerAddress)';

  // 1. The local network: Wi-Fi, cable, router.
  if (router.health == HopHealth.down) {
    return PathDiagnosis(PathProblem.local, PathLevel.bad, 'Wi-Fi or local network problem',
        '$theRouter stopped answering, and nothing gets out${viaVpn ? ', with or without the VPN' : ''}. '
            'Check the Wi-Fi signal, the cable or the router itself.',
        blame: PathHop.router);
  }
  if (router.health == HopHealth.silent && line.isDown && !iran.works && !vpnWorks) {
    return const PathDiagnosis(PathProblem.nothingAnswers, PathLevel.bad, 'Nothing answers',
        'Neither the router nor the internet answers. Check the Wi-Fi or cable, then the router.',
        blame: PathHop.router);
  }

  // 2. The line past the router.
  if (line.isDown) {
    if (iran.works) {
      if (vpnWorks) {
        return PathDiagnosis(PathProblem.international, PathLevel.info, 'Only the VPN gets abroad',
            'Iranian sites answer and $theVpn works, but nothing abroad answers without it: '
                'international access is cut or filtered on this line.',
            blame: PathHop.line);
      }
      return PathDiagnosis(PathProblem.international, PathLevel.bad, 'International internet is cut',
          'Iranian sites answer (${_ms(iran.rtt)}), but nothing abroad does${viaVpn ? ', with or without the VPN' : ''}. '
              'It\'s the internet access${viaVpn ? ', not the VPN' : ''}.',
          blame: PathHop.line);
    }
    return PathDiagnosis(PathProblem.line, PathLevel.bad, 'The internet line is down',
        '${router.works ? '$theRouter answers, but nothing' : 'Nothing'} gets past it'
            '${viaVpn ? ', with or without the VPN' : ''}. '
            'The modem, the ISP or a firewall such as Kerio is the problem${viaVpn ? ', not the VPN' : ''}.',
        blame: PathHop.line);
  }

  // 3. The VPN.
  if (vpn != null && vpn.isDown) {
    if (line.works) {
      return PathDiagnosis(PathProblem.vpn, PathLevel.bad, 'The VPN isn\'t working',
          'The line works without it (${_ms(line.rtt)} abroad), but nothing gets through $theVpn. '
              'Reconnect or try another server.',
          blame: PathHop.vpn);
    }
    if (line.health == HopHealth.unavailable) {
      return PathDiagnosis(PathProblem.vpn, PathLevel.bad, 'Nothing gets through the VPN',
          '${router.works ? '$theRouter answers, but ' : ''}IRNet can\'t check the line around $theVpn, '
              'so it can\'t tell whether the VPN or the line is down.',
          blame: PathHop.vpn);
    }
    return PathDiagnosis(PathProblem.vpn, PathLevel.bad, 'Nothing gets through the VPN',
        'Checking the line around $theVpn to tell which one it is…',
        blame: PathHop.vpn);
  }

  if (line.health == HopHealth.measuring) {
    final hasRouter = router.health != HopHealth.absent;
    return PathDiagnosis(PathProblem.measuring, PathLevel.measuring, 'Measuring…',
        viaVpn
            ? 'Checking ${hasRouter ? 'the router, ' : ''}the line around the VPN and the VPN.'
            : 'Checking ${hasRouter ? 'the router and ' : ''}the line.');
  }

  // 4. Weak links, closest to the device first; [_decide] split the blame.
  if (calls.below) {
    // Weak through a VPN that adds little, rather than on the line's own
    // numbers.
    final throughVpn = !calls.line && vpn != null;
    if (calls.local) {
      return PathDiagnosis(PathProblem.localWeak, PathLevel.warn, 'Wi-Fi or local network is unstable',
          throughVpn
              ? 'Through $theVpn: ${_numbers(vpn)}, but the VPN adds only ${_adds(vpn, line)}. '
                  'Much of the rest is on the way to the router: ${_numbers(router)}.'
              : 'To the router: ${_numbers(router)}, much of what the line shows (${_numbers(line)} abroad). '
                  'Everything past it suffers from this${viaVpn ? ', the VPN included' : ''}.',
          blame: PathHop.router);
    }
    final pastRouter = router.works ? ', mostly past the router' : '';
    return PathDiagnosis(PathProblem.lineWeak, PathLevel.warn, 'The line itself is weak',
        throughVpn
            ? 'Through $theVpn: ${_numbers(vpn)}, but the VPN adds only ${_adds(vpn, line)}. '
                'The rest comes from the line under it: ${_numbers(line)}$pastRouter.'
            : '${viaVpn ? 'Around the VPN' : 'Abroad'}: ${_numbers(line)}$pastRouter. '
                '${viaVpn ? 'The VPN can\'t do better than its line.' : 'The ISP or the modem is the weak part.'}',
        blame: PathHop.line);
  }
  if (vpn != null && calls.vpn) {
    if (line.works) {
      return PathDiagnosis(PathProblem.vpnWeak, PathLevel.warn, 'The VPN is the weak part',
          'The line is fine (${_numbers(line)}), but $theVpn adds ${_adds(vpn, line)}: '
              '${_numbers(vpn)} through it.',
          blame: PathHop.vpn);
    }
    return PathDiagnosis(PathProblem.vpnWeak, PathLevel.warn, 'The connection through the VPN is weak',
        'Through $theVpn: ${_numbers(vpn)}. IRNet can\'t check the line around it to compare.',
        blame: PathHop.vpn);
  }
  if (line.health == HopHealth.unavailable) {
    return PathDiagnosis(PathProblem.cantBypass, PathLevel.info,
        viaVpn ? 'Can\'t check the line around this VPN' : 'Can\'t check the line',
        line.note ?? 'IRNet\'s checks can\'t go around $theVpn, so only the router and the VPN are measured.');
  }

  final parts = <String>[
    if (router.works) 'router ${_ms(router.rtt)}',
    if (line.works) '${viaVpn ? 'line' : 'abroad'} ${_ms(line.rtt)}',
    if (iran.works) 'Iran ${_ms(iran.rtt)}',
    if (vpn != null && vpn.works) 'VPN ${_ms(vpn.rtt)}',
  ];
  final still = router.health == HopHealth.measuring ||
      line.health == HopHealth.measuring ||
      (vpn != null && vpn.health == HopHealth.measuring);
  final title = switch ((router.health != HopHealth.absent, viaVpn)) {
    (true, true) => 'Router, line and VPN look fine',
    (true, false) => 'Router and line look fine',
    (false, true) => 'Line and VPN look fine',
    (false, false) => 'The line looks fine',
  };
  return PathDiagnosis(PathProblem.fine, PathLevel.good, title,
      '${parts.isEmpty ? 'No losses' : _capitalize(parts.join(' · '))}${still ? ' (still measuring)' : ''}.');
}

String _capitalize(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

// ───────────────────────────── short reasons ─────────────────────────────

/// The metric [r] is worst at against [limits]: furthest over its limit (or
/// nearest to it), among [among] and those it has numbers for.
_Metric _worstOf(HopReport r, _Limits limits, {Iterable<_Metric> among = _Metric.values}) {
  _Metric? worst;
  var ratio = -1.0;
  for (final m in among) {
    final v = _metric(r, m);
    if (v == null) continue;
    final x = v / _limit(limits, m);
    if (x > ratio) {
      worst = m;
      ratio = x;
    }
  }
  return worst ?? (among.isEmpty ? _Metric.loss : among.first);
}

/// What made the way to the router the weak part: of the metrics that make
/// the path weak, one the router accounts for much of ([_decide]).
_Metric _localMetric(PathCheck c) {
  final through = c.calls.line ? c.line : (c.vpn ?? c.line);
  final candidates = _over(through, _pathLimits, scale: weakRelease).where((m) {
    final total = _metric(c.line, m);
    final mine = _metric(c.router, m);
    return total != null && total > 0 && mine != null && mine / total >= localBlameShare * weakRelease;
  }).toList();
  return _worstOf(c.router, _routerLimits, among: candidates.isEmpty ? _Metric.values : candidates);
}

/// What the VPN adds most of on top of [line], against what it may add.
_Metric _vpnMetric(HopReport vpn, HopReport line) {
  final over = _over(vpn, _pathLimits, scale: weakRelease);
  _Metric? worst;
  var ratio = double.negativeInfinity;
  for (final m in over.isEmpty ? _Metric.values : over) {
    final x = _added(vpn, line, m) / _vpnBlame(m);
    if (x > ratio) {
      worst = m;
      ratio = x;
    }
  }
  return worst!;
}

double _nonNegative(double v) => v < 0 ? 0 : v;

/// The verdict of [c] in a few plain words, with the number behind it, for
/// history and reports: "the Wi-Fi to the router lost 30% of pings". It
/// doesn't name the hop ([PathDiagnosis.blame] does) and starts lowercase.
/// [local]: what joins the device to the router ("Wi-Fi", "LAN").
String pathReason(PathCheck c, {String local = 'local network'}) {
  final router = c.router;
  final line = c.line;
  final vpn = c.vpn;
  switch (c.diagnosis.problem) {
    case PathProblem.measuring:
      return 'still measuring';
    case PathProblem.offline:
      return 'no Wi-Fi, Ethernet or mobile data connection';
    case PathProblem.local:
      return 'the router stopped answering and nothing got out';
    case PathProblem.nothingAnswers:
      return 'neither the router nor the internet answered';
    case PathProblem.line:
      return router.works ? 'the router answered, but nothing got past it' : 'nothing got past the router';
    case PathProblem.international:
      return vpn?.works ?? false
          ? 'nothing abroad answered without the VPN; Iranian sites did'
          : 'international access was cut; Iranian sites still answered';
    case PathProblem.vpn:
      return line.works
          ? 'nothing got through the VPN while the line worked (${_ms(line.rtt)} abroad)'
          : 'nothing got through the VPN, and the line around it couldn\'t be checked';
    case PathProblem.localWeak:
      final m = _localMetric(c);
      final v = _metric(router, m);
      return switch (m) {
        _Metric.loss => 'the $local to the router lost ${_pct(v)} of pings',
        _Metric.rtt => 'the $local to the router was slow: ${_ms(v)} a ping',
        _Metric.jitter => 'the $local to the router was unsteady: ${_ms(v)} jitter',
      };
    case PathProblem.lineWeak:
      if (!c.calls.line && vpn != null) {
        // Weak through a VPN that adds little to its line.
        final m = _worstOf(vpn, _pathLimits);
        final added = _nonNegative(_added(vpn, line, m));
        return switch (m) {
          _Metric.loss =>
            'the line lost ${_pct(line.loss)} of packets; the VPN added only ${_pct(added)} (${_pct(vpn.loss)} through it)',
          _Metric.rtt => 'the line took ${_ms(line.rtt)}; the VPN added only ${_ms(added)} (${_ms(vpn.rtt)} through it)',
          _Metric.jitter =>
            'the line\'s jitter was ${_ms(line.jitter)}; the VPN added only ${_ms(added)} (${_ms(vpn.jitter)} through it)',
        };
      }
      final m = _worstOf(line, _pathLimits);
      final where = vpn != null ? 'the line around the VPN' : 'the line abroad';
      return switch (m) {
        _Metric.loss => '$where lost ${_pct(line.loss)} of packets',
        _Metric.rtt => '$where was slow: ${_ms(line.rtt)}',
        _Metric.jitter => '$where was unsteady: ${_ms(line.jitter)} jitter',
      };
    case PathProblem.vpnWeak:
      if (vpn == null) return 'the connection through the VPN was weak';
      if (!line.works) {
        final m = _worstOf(vpn, _pathLimits);
        final what = switch (m) {
          _Metric.loss => 'lost ${_pct(vpn.loss)} of packets',
          _Metric.rtt => 'was slow: ${_ms(vpn.rtt)}',
          _Metric.jitter => 'was unsteady: ${_ms(vpn.jitter)} jitter',
        };
        return 'the path through the VPN $what; the line around it couldn\'t be checked';
      }
      final m = _vpnMetric(vpn, line);
      final added = _nonNegative(_added(vpn, line, m));
      return switch (m) {
        _Metric.loss => 'the VPN lost ${_pct(added)} more packets than the line (${_pct(vpn.loss)} through it)',
        _Metric.rtt => 'the VPN added ${_ms(added)} on top of the line (${_ms(vpn.rtt)} through it)',
        _Metric.jitter => 'the VPN added ${_ms(added)} of jitter on top of the line (${_ms(vpn.jitter)} through it)',
      };
    case PathProblem.cantBypass:
      return 'the line around the VPN couldn\'t be checked, so there was nothing to compare with';
    case PathProblem.fine:
      final hops = [if (router.health != HopHealth.absent) 'router', 'line', if (vpn != null) 'VPN'];
      final list = hops.length == 1 ? hops.single : '${hops.sublist(0, hops.length - 1).join(', ')} and ${hops.last}';
      return '$list looked fine';
  }
}
