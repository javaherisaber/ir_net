/// The numbers behind the speed test, kept free of I/O so they can be tested.
library;

import 'dart:math' as math;

/// Ping and jitter from round-trip samples (ms), the way speedtest.net
/// reports them: ping is the fastest round trip, jitter the average change
/// between consecutive ones.
class LatencyStats {
  const LatencyStats({required this.ping, required this.jitter, required this.samples, this.lost = 0});

  final double ping;
  final double jitter;
  final List<double> samples;

  /// Requests that got no answer.
  final int lost;

  static LatencyStats? of(List<double> samples, {int lost = 0}) {
    if (samples.isEmpty) return null;
    final ping = samples.reduce(math.min);
    var jitter = 0.0;
    if (samples.length > 1) {
      var sum = 0.0;
      for (var i = 1; i < samples.length; i++) {
        sum += (samples[i] - samples[i - 1]).abs();
      }
      jitter = sum / (samples.length - 1);
    }
    return LatencyStats(ping: ping, jitter: jitter, samples: List.unmodifiable(samples), lost: lost);
  }
}

/// Bytes per second → megabits per second.
double mbps(double bytesPerSecond) => bytesPerSecond * 8 / 1e6;

/// Turns a running byte count into a speed.
///
/// The first [grace] after data starts flowing is left out of the result:
/// TCP is still ramping up and buffers are filling (speedtest.net and
/// LibreSpeed do the same). [current] is the speed over the last [window],
/// for the live gauge.
class ThroughputMeter {
  ThroughputMeter({required this.grace, this.window = const Duration(milliseconds: 1500)});

  final Duration grace;
  final Duration window;

  int _total = 0;
  Duration? _firstByteAt;
  Duration? _graceEndAt;
  int _bytesAtGraceEnd = 0;
  final _marks = <(Duration, int)>[];

  int get totalBytes => _total;

  /// When data started flowing, from the phase's start.
  Duration? get firstByteAt => _firstByteAt;

  bool get graceOver => _graceEndAt != null;

  /// Adds [bytes] received (or sent) at [at] since the phase began.
  void add(int bytes, Duration at) {
    if (bytes <= 0) return;
    _firstByteAt ??= at;
    _total += bytes;
  }

  /// Called on every tick; closes the grace period and keeps the window.
  void mark(Duration at) {
    final first = _firstByteAt;
    if (first != null && _graceEndAt == null && at - first >= grace) {
      _graceEndAt = at;
      _bytesAtGraceEnd = _total;
    }
    _marks.add((at, _total));
    while (_marks.length > 2 && at - _marks[1].$1 >= window) {
      _marks.removeAt(0);
    }
  }

  /// Speed over the last [window], in Mbps; null before data flows.
  double? current(Duration at) {
    if (_firstByteAt == null || _marks.isEmpty) return null;
    final (from, bytes) = _marks.first;
    final span = at - from;
    if (span <= Duration.zero) return null;
    return mbps((_total - bytes) / (span.inMicroseconds / 1e6));
  }

  /// The phase's result in Mbps: everything after the grace period, or the
  /// whole run when it was too short to have one. Null with no data at all.
  double? result(Duration at) {
    final first = _firstByteAt;
    if (first == null) return null;
    final graceEnd = _graceEndAt;
    if (graceEnd != null && at - graceEnd >= const Duration(milliseconds: 500)) {
      return mbps((_total - _bytesAtGraceEnd) / ((at - graceEnd).inMicroseconds / 1e6));
    }
    final span = at - first;
    if (span <= Duration.zero) return null;
    return mbps(_total / (span.inMicroseconds / 1e6));
  }
}

/// The speedometer's scale (Mbps), like speedtest.net's: even steps between
/// uneven ticks so 3 Mbps and 300 Mbps both read well.
const gaugeTicks = <double>[0, 1, 5, 10, 20, 50, 100, 250, 500, 1000];

/// Where [value] sits on the gauge, 0…1.
double gaugeFraction(double value) {
  if (value.isNaN || value <= 0) return 0;
  final last = gaugeTicks.length - 1;
  for (var i = 1; i <= last; i++) {
    if (value <= gaugeTicks[i]) {
      final lo = gaugeTicks[i - 1], hi = gaugeTicks[i];
      return ((i - 1) + (value - lo) / (hi - lo)) / last;
    }
  }
  return 1;
}

/// "48.2", "312", "0.85".
String formatMbps(double? value) {
  if (value == null) return '—';
  if (value < 1) return value.toStringAsFixed(2);
  if (value < 100) return value.toStringAsFixed(1);
  return value.round().toString();
}

/// "23", "4.5".
String formatLatency(double? ms) {
  if (ms == null) return '—';
  return ms < 10 ? ms.toStringAsFixed(1) : ms.round().toString();
}
