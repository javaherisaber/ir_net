/// The numbers behind "Assess connection": what each part measured and the
/// 1–10 rating they add up to. Kept free of I/O so it can be tested.
library;

import 'dart:math' as math;

import 'quality.dart';

/// The monitored sites, checked [rounds] times.
class LeakPart {
  const LeakPart({required this.sites, required this.rounds, this.failures = 0, this.failedSites = const {}});

  /// Sites on the list.
  final int sites;

  /// Rounds finished so far.
  final int rounds;

  /// Checks that failed, over all rounds.
  final int failures;

  /// Failures per site, for the sites that failed at least once.
  final Map<String, int> failedSites;

  int get checks => sites * rounds;

  /// 0…1; null before the first round ends.
  double? get failRate => checks == 0 ? null : failures / checks;
}

/// Round trips to a well-known HTTPS server.
class PingPart {
  const PingPart({required this.sent, required this.received, this.ping, this.jitter});

  /// From round-trip samples (ms) and the probes that got no answer.
  factory PingPart.of(List<double> samples, {int lost = 0}) {
    if (samples.isEmpty) return PingPart(sent: lost, received: 0);
    final avg = samples.reduce((a, b) => a + b) / samples.length;
    var jitter = 0.0;
    if (samples.length > 1) {
      var sum = 0.0;
      for (var i = 1; i < samples.length; i++) {
        sum += (samples[i] - samples[i - 1]).abs();
      }
      jitter = sum / (samples.length - 1);
    }
    return PingPart(sent: samples.length + lost, received: samples.length, ping: avg, jitter: jitter);
  }

  final int sent;
  final int received;

  /// Average round trip, ms; null when nothing answered.
  final double? ping;

  /// Average change between consecutive round trips, ms.
  final double? jitter;

  double get lossPercent => sent == 0 ? 0 : (sent - received) * 100 / sent;
}

/// Download and upload from a speed test.
class SpeedPart {
  const SpeedPart({this.download, this.upload, this.server, this.error});

  /// Mbps; null when that phase didn't finish.
  final double? download;
  final double? upload;

  /// The speed test server, by name.
  final String? server;

  /// Why the test stopped early.
  final String? error;
}

/// Each part scored 0…1, and the rating: [value] out of 10 with a grade.
class AssessmentRating {
  const AssessmentRating({required this.value, required this.grade, this.leaks, this.ping, this.speed});

  /// 1–10.
  final int value;
  final QualityGrade grade;

  /// Part scores, 0…1; null for a part that wasn't measured.
  final double? leaks;
  final double? ping;
  final double? speed;

  /// How much each part counts towards the rating.
  static const leakWeight = 0.3;
  static const pingWeight = 0.35;
  static const speedWeight = 0.35;

  /// Download from [downloadFloor] Mbps (scores 0) up to [downloadTop]
  /// (scores 1), on a log scale: 5 → 10 Mbps matters more than 50 → 55.
  static const downloadFloor = 0.5;
  static const downloadTop = 50.0;
  static const uploadFloor = 0.25;
  static const uploadTop = 25.0;

  /// The rating from what was measured; parts left null don't count, and the
  /// others share their weight. Null when nothing was measured.
  static AssessmentRating? of({LeakPart? leaks, PingPart? ping, SpeedPart? speed}) {
    final leakScore = leakScoreOf(leaks);
    final pingScore = pingScoreOf(ping);
    final speedScore = speedScoreOf(speed);
    var sum = 0.0;
    var weights = 0.0;
    void add(double? score, double weight) {
      if (score == null) return;
      sum += score * weight;
      weights += weight;
    }

    add(leakScore, leakWeight);
    add(pingScore, pingWeight);
    add(speedScore, speedWeight);
    if (weights == 0) return null;
    final value = (sum / weights * 10).round().clamp(1, 10);
    return AssessmentRating(
      value: value,
      grade: gradeOf(value),
      leaks: leakScore,
      ping: pingScore,
      speed: speedScore,
    );
  }

  /// The share of checks that passed.
  static double? leakScoreOf(LeakPart? leaks) {
    final rate = leaks?.failRate;
    return rate == null ? null : 1 - rate;
  }

  /// The Network quality score (ITU-T E-model) of ping, jitter and loss;
  /// 0 when nothing answered.
  static double? pingScoreOf(PingPart? ping) {
    if (ping == null || ping.sent == 0) return null;
    if (ping.received == 0) return 0;
    final r = QualityScore.rFactor(latencyMs: ping.ping!, jitterMs: ping.jitter ?? 0, lossPercent: ping.lossPercent);
    return QualityScore.fromR(r).value / 100;
  }

  /// Download counts 60%, upload 40%; a phase that didn't finish scores 0.
  static double? speedScoreOf(SpeedPart? speed) {
    if (speed == null) return null;
    return 0.6 * _logScale(speed.download ?? 0, downloadFloor, downloadTop) +
        0.4 * _logScale(speed.upload ?? 0, uploadFloor, uploadTop);
  }

  static double _logScale(double value, double floor, double top) {
    if (value <= floor) return 0;
    if (value >= top) return 1;
    return math.log(value / floor) / math.log(top / floor);
  }

  /// The Network quality grades, on the 10-point scale: 9–10 Excellent,
  /// 8 Good, 6–7 Fair, 4–5 Poor, 1–3 Bad.
  static QualityGrade gradeOf(int value) => QualityScore.gradeOf(value * 10);
}
