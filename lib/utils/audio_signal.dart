import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ir_net/data/call_devices.dart';

/// Sample rate the device checks record and play at.
const testSampleRate = 48000;

/// dBFS of an amplitude (−120 for digital silence).
double toDb(double amplitude) => amplitude <= 1e-6 ? -120 : 20 * math.log(amplitude) / math.ln10;

/// A rising sweep from [from] to [to] Hz under a Hann window: what the delay
/// check plays. Its autocorrelation is a single sharp peak, so a copy can be
/// found in a noisy, echoing recording to a fraction of a millisecond.
Float32List sweep({
  int sampleRate = testSampleRate,
  double from = 1200,
  double to = 6000,
  Duration length = const Duration(milliseconds: 40),
  double amplitude = 0.7,
}) {
  final n = (sampleRate * length.inMicroseconds / 1e6).round();
  final out = Float32List(n);
  final seconds = n / sampleRate;
  final rate = (to - from) / seconds;
  for (var i = 0; i < n; i++) {
    final t = i / sampleRate;
    final window = 0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1));
    out[i] = amplitude * window * math.sin(2 * math.pi * (from * t + rate * t * t / 2));
  }
  return out;
}

/// The "Test speaker" sound: three rising bell notes (an A major chord).
Float32List chime({int sampleRate = testSampleRate, double amplitude = 0.4}) {
  const notes = [(0.0, 880.0), (0.17, 1108.73), (0.34, 1318.51)];
  final out = Float32List((sampleRate * 1.5).round());
  for (final (start, freq) in notes) {
    final first = (start * sampleRate).round();
    for (var i = first; i < out.length; i++) {
      final t = (i - first) / sampleRate;
      final attack = math.min(1.0, t / 0.006);
      final decay = math.exp(-t / 0.32);
      final bell = math.sin(2 * math.pi * freq * t) + 0.3 * math.sin(4 * math.pi * freq * t) * math.exp(-t / 0.12);
      out[i] += attack * decay * bell;
    }
  }
  var peak = 0.0;
  for (final v in out) {
    peak = math.max(peak, v.abs());
  }
  final scale = peak == 0 ? 0.0 : amplitude / peak;
  for (var i = 0; i < out.length; i++) {
    out[i] *= scale;
  }
  // Fade the tail out so it doesn't click.
  final fade = (sampleRate * 0.05).round();
  for (var i = 0; i < fade; i++) {
    out[out.length - 1 - i] *= i / fade;
  }
  return out;
}

/// RMS of each [frame]-long slice of [samples] (for a level meter that
/// follows a sound while it plays).
List<double> envelope(Float32List samples, int frame) {
  final out = <double>[];
  for (var start = 0; start < samples.length; start += frame) {
    final end = math.min(samples.length, start + frame);
    var sum = 0.0;
    for (var i = start; i < end; i++) {
      sum += samples[i] * samples[i];
    }
    out.add(math.sqrt(sum / (end - start)));
  }
  return out;
}

/// [samples] as a 16-bit mono WAV file.
Uint8List wav16(Float32List samples, int sampleRate) {
  final bytes = ByteData(44 + samples.length * 2);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      bytes.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  bytes.setUint32(4, 36 + samples.length * 2, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little); // PCM
  bytes.setUint16(22, 1, Endian.little); // mono
  bytes.setUint32(24, sampleRate, Endian.little);
  bytes.setUint32(28, sampleRate * 2, Endian.little);
  bytes.setUint16(32, 2, Endian.little);
  bytes.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  bytes.setUint32(40, samples.length * 2, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    bytes.setInt16(44 + i * 2, (samples[i].clamp(-1.0, 1.0) * 32767).round(), Endian.little);
  }
  return bytes.buffer.asUint8List();
}

/// Turns the microphone's chunks into a [MicReading]: level, recent peak,
/// background noise, and whether it's hearing anything at all.
class MicAnalyzer {
  MicAnalyzer({
    this.window = const Duration(seconds: 5),
    this.hearingFor = const Duration(milliseconds: 1500),
    this.silentAfter = const Duration(milliseconds: 1200),
  });

  final Duration window;

  /// A sound this recent still counts as "hearing you".
  final Duration hearingFor;

  /// This long with nothing but zeros means the input is muted or blocked.
  final Duration silentAfter;

  final _chunks = ListQueue<_ChunkLevel>();
  int? _firstAt;

  void reset() {
    _chunks.clear();
    _firstAt = null;
  }

  MicReading add(Float32List samples, int atMicros) {
    _firstAt ??= atMicros;
    var sum = 0.0, peak = 0.0;
    for (final v in samples) {
      sum += v * v;
      final a = v.abs();
      if (a > peak) peak = a;
    }
    final rms = samples.isEmpty ? 0.0 : math.sqrt(sum / samples.length);
    _chunks.add(_ChunkLevel(atMicros, toDb(rms), toDb(peak), peak == 0));
    while (_chunks.isNotEmpty && atMicros - _chunks.first.at > window.inMicroseconds) {
      _chunks.removeFirst();
    }
    return reading(atMicros);
  }

  MicReading reading(int nowMicros) {
    if (_chunks.isEmpty) return MicReading.quiet;
    final levels = [for (final c in _chunks) if (!c.zero) c.rmsDb]..sort();
    // The quiet floor: a low percentile, so speech doesn't lift it.
    final noise = levels.isEmpty ? null : levels[(levels.length * 0.15).floor()];
    var peak = -120.0;
    var hearing = false, clipping = false, anySound = false;
    for (final c in _chunks) {
      if (nowMicros - c.at <= 3000000) peak = math.max(peak, c.peakDb);
      if (nowMicros - c.at <= hearingFor.inMicroseconds && noise != null && c.rmsDb > math.max(noise + 12, -55)) {
        hearing = true;
      }
      if (nowMicros - c.at <= 2000000 && c.peakDb > -0.1) clipping = true;
      if (nowMicros - c.at <= silentAfter.inMicroseconds && !c.zero) anySound = true;
    }
    final longEnough = nowMicros - _firstAt! >= silentAfter.inMicroseconds;
    return MicReading(
      levelDb: _chunks.last.rmsDb,
      peakDb: peak,
      noiseDb: noise,
      hearing: hearing,
      silent: longEnough && !anySound,
      clipping: clipping,
    );
  }
}

class _ChunkLevel {
  const _ChunkLevel(this.at, this.rmsDb, this.peakDb, this.zero);
  final int at;
  final double rmsDb;
  final double peakDb;
  final bool zero;
}

/// Places recorded samples on the app's clock. The microphone delivers
/// chunks some time after their last sample was captured, so each arrival
/// bounds when sample 0 became available; delivery delays only ever add, so
/// the lowest bound over recent chunks is the best estimate. Sample n then
/// reached IRNet at about `offset + n / rate`, input latency included.
class SampleClock {
  SampleClock(this.sampleRate, {this.keep = const Duration(seconds: 8)});

  final int sampleRate;
  final Duration keep;
  int _samples = 0;
  final _bounds = ListQueue<(int, double)>();

  /// Samples seen so far.
  int get samples => _samples;

  void add(int count, int arrivalMicros) {
    _samples += count;
    _bounds.add((arrivalMicros, arrivalMicros - _samples * 1e6 / sampleRate));
    while (_bounds.isNotEmpty && arrivalMicros - _bounds.first.$1 > keep.inMicroseconds) {
      _bounds.removeFirst();
    }
  }

  /// When sample 0 became available, from chunks that arrived after [since]
  /// (skip the start-up burst and any earlier dropout). Null without data.
  double? offsetMicros({int? since}) {
    double? best;
    for (final (at, offset) in _bounds) {
      if (since != null && at < since) continue;
      if (best == null || offset < best) best = offset;
    }
    return best;
  }

  void reset() {
    _samples = 0;
    _bounds.clear();
  }
}

/// The last few seconds of recorded samples, addressed by their index since
/// recording started.
class SampleRing {
  SampleRing(int capacity) : _data = Float32List(capacity);

  final Float32List _data;
  int _end = 0;

  /// Index after the newest sample.
  int get end => _end;

  /// Index of the oldest sample still kept.
  int get start => math.max(0, _end - _data.length);

  void add(Float32List samples) {
    for (final v in samples) {
      _data[_end % _data.length] = v;
      _end++;
    }
  }

  /// Samples [from, to), clipped to what is still kept (missing ones are 0).
  Float32List slice(int from, int to) {
    final out = Float32List(math.max(0, to - from));
    for (var i = math.max(from, start); i < math.min(to, _end); i++) {
      out[i - from] = _data[i % _data.length];
    }
    return out;
  }

  void reset() => _end = 0;
}

/// Where [reference] best matches inside [signal], by normalised
/// cross-correlation over every offset (FFT, so a second of audio takes a few
/// milliseconds). [score] is 1 for an exact copy at any volume and stays
/// near 0.1 for unrelated noise.
({int offset, double score}) findSignal(Float32List signal, Float32List reference) {
  final m = reference.length;
  final positions = signal.length - m + 1;
  if (m == 0 || positions <= 0) return (offset: 0, score: 0);
  var n = 1;
  while (n < signal.length + m) {
    n <<= 1;
  }
  final aRe = Float64List(n), aIm = Float64List(n);
  final bRe = Float64List(n), bIm = Float64List(n);
  for (var i = 0; i < signal.length; i++) {
    aRe[i] = signal[i];
  }
  var refEnergy = 0.0;
  for (var i = 0; i < m; i++) {
    bRe[i] = reference[i];
    refEnergy += reference[i] * reference[i];
  }
  fft(aRe, aIm);
  fft(bRe, bIm);
  // signal × conj(reference): the correlation at every lag.
  for (var i = 0; i < n; i++) {
    final re = aRe[i] * bRe[i] + aIm[i] * bIm[i];
    final im = aIm[i] * bRe[i] - aRe[i] * bIm[i];
    aRe[i] = re;
    aIm[i] = im;
  }
  fft(aRe, aIm, inverse: true);

  // Energy of each window of the signal, from running sums.
  final prefix = Float64List(signal.length + 1);
  for (var i = 0; i < signal.length; i++) {
    prefix[i + 1] = prefix[i] + signal[i] * signal[i];
  }
  final refNorm = math.sqrt(refEnergy);
  // A floor for silent stretches, so 0/0 doesn't look like a match.
  final floor = refEnergy * 1e-6;
  var best = 0, bestScore = 0.0;
  for (var k = 0; k < positions; k++) {
    final energy = prefix[k + m] - prefix[k];
    final score = aRe[k].abs() / (refNorm * math.sqrt(math.max(energy, floor)));
    if (score > bestScore) {
      bestScore = score;
      best = k;
    }
  }
  return (offset: best, score: bestScore.clamp(0.0, 1.0));
}

/// In-place radix-2 FFT; [re] and [im] are a power of two long.
void fft(Float64List re, Float64List im, {bool inverse = false}) {
  final n = re.length;
  for (var i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      final tr = re[i];
      re[i] = re[j];
      re[j] = tr;
      final ti = im[i];
      im[i] = im[j];
      im[j] = ti;
    }
  }
  for (var len = 2; len <= n; len <<= 1) {
    final half = len >> 1;
    final angle = (inverse ? 2 : -2) * math.pi / len;
    final cosTable = Float64List(half), sinTable = Float64List(half);
    for (var k = 0; k < half; k++) {
      cosTable[k] = math.cos(angle * k);
      sinTable[k] = math.sin(angle * k);
    }
    for (var i = 0; i < n; i += len) {
      for (var k = 0; k < half; k++) {
        final a = i + k, b = a + half;
        final tRe = re[b] * cosTable[k] - im[b] * sinTable[k];
        final tIm = re[b] * sinTable[k] + im[b] * cosTable[k];
        re[b] = re[a] - tRe;
        im[b] = im[a] - tIm;
        re[a] += tRe;
        im[a] += tIm;
      }
    }
  }
  if (inverse) {
    for (var i = 0; i < n; i++) {
      re[i] /= n;
      im[i] /= n;
    }
  }
}

/// Finds each played [probe] in the microphone's recording.
///
/// [playedAt] are the app-clock times (µs) each probe was started, [clock]
/// places the recording on that clock and [ring] holds it. A probe counts as
/// heard when it matches with at least [minScore] within [maxDelay].
AudioDelayResult analyzeDelay({
  required Float32List probe,
  required List<int> playedAt,
  required SampleClock clock,
  required SampleRing ring,
  required int sampleRate,
  int? clockSince,
  Duration maxDelay = const Duration(milliseconds: 750),
  double minScore = 0.3,
  String? speaker,
  String? microphone,
  DateTime? at,
}) {
  final offset = clock.offsetMicros(since: clockSince);
  final delays = <double>[];
  var scoreSum = 0.0;
  if (offset != null) {
    for (final played in playedAt) {
      // The sample that became available when the probe started; a little
      // slack before it in case the clock estimate runs late.
      final startIndex = ((played - offset) * sampleRate / 1e6).floor();
      final from = startIndex - sampleRate ~/ 100;
      final to = startIndex + (maxDelay.inMicroseconds * sampleRate / 1e6).ceil() + probe.length;
      if (from < ring.start || to > ring.end) continue;
      final found = findSignal(ring.slice(from, to), probe);
      if (found.score < minScore) continue;
      scoreSum += found.score;
      delays.add(math.max(0.0, (from + found.offset - startIndex) * 1000 / sampleRate));
    }
  }
  return AudioDelayResult(
    at: at ?? DateTime.now(),
    probes: playedAt.length,
    delaysMs: delays,
    score: delays.isEmpty ? 0 : scoreSum / delays.length,
    speaker: speaker,
    microphone: microphone,
  );
}
