/// The "Where it breaks" verdict over time: which hop the card blamed in each
/// past minute, kept next to the per-minute quality history.
library;

import 'dart:math' as math;

import 'path_check.dart';

/// What the "Where it breaks" card showed at one moment.
class PathMoment {
  const PathMoment(this.problem, this.reason, {this.blame});

  /// The verdict [check] shows, with its short reason ([pathReason]).
  factory PathMoment.of(PathCheck check, {String local = 'local network'}) =>
      PathMoment(check.diagnosis.problem, pathReason(check, local: local), blame: check.diagnosis.blame);

  final PathProblem problem;
  final PathHop? blame;

  /// "the Wi-Fi to the router lost 30% of pings".
  final String reason;
}

/// How long one verdict was shown during one minute: a `path_minute` row,
/// or (in [PathBin]) its sum over a chart bucket.
class PathMinute {
  PathMinute({
    required this.start,
    required this.problem,
    required this.seconds,
    required this.reason,
    this.blame,
  });

  /// Minute (or bucket) start, seconds since epoch.
  final int start;
  final PathProblem problem;
  PathHop? blame;

  /// How long the card showed this verdict in that minute.
  double seconds;

  /// The latest short reason for it in that minute.
  String reason;

  /// A problem the card blames something for, or no connection at all.
  bool get isProblem => blame != null || problem == PathProblem.offline;

  static final _problems = PathProblem.values.asNameMap();
  static final _hops = PathHop.values.asNameMap();

  /// A stored row; null for a verdict this version doesn't know.
  static PathMinute? fromRow(Map<String, Object?> row, {String startColumn = 'ts'}) {
    final problem = _problems[row['problem']];
    if (problem == null) return null;
    return PathMinute(
      start: (row[startColumn] as num).toInt(),
      problem: problem,
      blame: _hops[row['blame']],
      seconds: (row['secs'] as num?)?.toDouble() ?? 0,
      reason: row['reason'] as String? ?? '',
    );
  }
}

/// Times the verdict the card shows, minute by minute. [record] is called
/// whenever the check is judged again: the verdict shown since the last
/// call is credited to the minutes it covered, up to [maxGap] (a suspended
/// process doesn't count). A null moment means nothing was checked.
class PathRecorder {
  PathRecorder({this.maxGap = const Duration(seconds: 10)});

  /// The longest stretch one verdict is credited with between two calls.
  Duration maxGap;

  ({DateTime at, PathMoment moment})? _shown;
  final _pending = <(int, PathProblem), PathMinute>{};

  /// A verdict is being shown, to be credited on the next call.
  bool get isOpen => _shown != null;

  void record(DateTime now, PathMoment? moment) {
    final shown = _shown;
    if (shown != null && now.isAfter(shown.at)) {
      final cap = shown.at.add(maxGap);
      _credit(shown.moment, shown.at, now.isAfter(cap) ? cap : now);
    }
    _shown = moment == null ? null : (at: now, moment: moment);
  }

  void _credit(PathMoment moment, DateTime from, DateTime to) {
    var at = from.millisecondsSinceEpoch;
    final end = to.millisecondsSinceEpoch;
    while (at < end) {
      final minute = at ~/ 60000 * 60;
      final until = math.min(end, (minute + 60) * 1000);
      final entry = _pending.putIfAbsent(
          (minute, moment.problem),
          () => PathMinute(start: minute, problem: moment.problem, seconds: 0, reason: moment.reason));
      entry
        ..seconds += (until - at) / 1000
        ..reason = moment.reason
        ..blame = moment.blame;
      at = until;
    }
  }

  /// What was credited since the last call, to be added to the stored rows.
  List<PathMinute> takePending() {
    final out = _pending.values.toList();
    _pending.clear();
    return out;
  }

  /// Forgets everything, as for cleared history.
  void clear() {
    _pending.clear();
    _shown = null;
  }
}

/// The verdicts of one chart bucket: how long each was shown in it.
class PathBin {
  PathBin(this.start, this.verdicts);

  /// Bucket start, seconds since epoch.
  final int start;

  /// One per verdict, with its time in the bucket and its latest reason.
  final List<PathMinute> verdicts;

  /// Time the check ran in this bucket.
  double get checkedSeconds => verdicts.fold(0.0, (t, v) => t + v.seconds);

  /// Time spent blaming [hop].
  double secondsFor(PathHop hop) => verdicts.where((v) => v.blame == hop).fold(0.0, (t, v) => t + v.seconds);

  /// The verdict that explains this bucket: the hop blamed the longest (or
  /// no connection at all), and of its verdicts the one shown the longest;
  /// with no problem found, the verdict shown the longest.
  late final PathMinute? lead = () {
    if (verdicts.isEmpty) return null;
    final problems = verdicts.where((v) => v.isProblem).toList();
    if (problems.isEmpty) return verdicts.reduce((a, b) => b.seconds > a.seconds ? b : a);
    final byCulprit = <Object, double>{};
    for (final v in problems) {
      byCulprit.update(v.blame ?? v.problem, (t) => t + v.seconds, ifAbsent: () => v.seconds);
    }
    final culprit = byCulprit.entries.reduce((a, b) => b.value > a.value ? b : a).key;
    return problems.where((v) => (v.blame ?? v.problem) == culprit).reduce((a, b) => b.seconds > a.seconds ? b : a);
  }();
}

/// The verdict of a weak stretch in one word or two: "Router", "Line",
/// "VPN", "Offline", "None", "Can't tell" or "Not checked".
String pathVerdictLabel(PathMinute? lead) {
  if (lead == null) return 'Not checked';
  final blame = lead.blame;
  if (blame != null) return blame.label;
  return switch (lead.problem) {
    PathProblem.offline => 'Offline',
    PathProblem.fine => 'None',
    _ => 'Can\'t tell',
  };
}

/// [pathVerdictLabel] with what it means: "Router (Wi-Fi / LAN)",
/// "No weak hop found", "Not checked".
String pathVerdictTitle(PathMinute? lead) {
  if (lead == null) return 'Not checked';
  final blame = lead.blame;
  if (blame != null) return '${blame.label} (${blame.detail})';
  return switch (lead.problem) {
    PathProblem.offline => 'No connection',
    PathProblem.fine => 'No weak hop found',
    _ => 'Can\'t tell',
  };
}

/// Why a stretch has no verdict.
const pathNotChecked = 'the “Where it breaks” check runs only while its card is on screen, plus a minute';

/// Why nothing is ever checked on iOS and the web, where probes can't be
/// tied to Wi-Fi / Ethernet.
const pathCantCheck = 'this device can\'t run the “Where it breaks” check';
