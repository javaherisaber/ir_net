import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:ir_net/utils/audio_signal.dart';

Float32List _noise(int n, double amplitude, Random rnd) =>
    Float32List.fromList([for (var i = 0; i < n; i++) amplitude * (rnd.nextDouble() * 2 - 1)]);

void main() {
  group('findSignal', () {
    test('finds a quiet, echoing copy of the sweep in noise', () {
      final rnd = Random(7);
      final probe = sweep();
      final signal = _noise(48000, 0.02, rnd);
      const at = 17321;
      for (var i = 0; i < probe.length; i++) {
        signal[at + i] += 0.08 * probe[i];
        // A wall's echo 6 ms later.
        signal[at + 288 + i] += 0.03 * probe[i];
      }
      final found = findSignal(signal, probe);
      expect(found.offset, at);
      expect(found.score, greaterThan(0.5));
    });

    test('scores unrelated noise low', () {
      final rnd = Random(3);
      final found = findSignal(_noise(36000, 0.05, rnd), sweep());
      expect(found.score, lessThan(0.15));
    });

    test('an inverted copy matches as well (speakers can flip polarity)', () {
      final probe = sweep();
      final signal = Float32List(10000);
      for (var i = 0; i < probe.length; i++) {
        signal[4000 + i] = -0.5 * probe[i];
      }
      final found = findSignal(signal, probe);
      expect(found.offset, 4000);
      expect(found.score, closeTo(1, 1e-6));
    });

    test('silence is no match', () {
      expect(findSignal(Float32List(8000), sweep()).score, lessThan(0.01));
    });
  });

  group('analyzeDelay', () {
    // A recording made the way the microphone delivers it: 2048-sample chunks
    // that reach the app 12 ms (input latency) plus a few ms of jitter after
    // their last sample was captured.
    ({SampleClock clock, SampleRing ring, List<int> played}) record({
      required double outputLatencyMs,
      required double level,
      int probes = 3,
      bool heard = true,
    }) {
      const rate = testSampleRate;
      const t0 = 1000000; // µs: sample 0 captured
      final rnd = Random(11);
      final probe = sweep();
      final signal = _noise(rate * 5, 0.01, rnd);
      final played = <int>[];
      for (var j = 0; j < probes; j++) {
        final at = t0 + 1500000 + j * 900000;
        played.add(at);
        if (!heard) continue;
        // Out of the speaker after the output latency, plus 1 ms of air.
        final index = ((at + (outputLatencyMs + 1) * 1000 - t0) * rate / 1e6).round();
        for (var i = 0; i < probe.length; i++) {
          signal[index + i] += level * probe[i];
        }
      }
      final clock = SampleClock(rate);
      final ring = SampleRing(rate * 6);
      const chunk = 2048;
      for (var start = 0; start + chunk <= signal.length; start += chunk) {
        final jitter = (start ~/ chunk) % 9 == 4 ? 0 : 1000 + rnd.nextInt(7000);
        final arrival = t0 + ((start + chunk) * 1e6 / rate).round() + 12000 + jitter;
        ring.add(Float32List.sublistView(signal, start, start + chunk));
        clock.add(chunk, arrival);
      }
      return (clock: clock, ring: ring, played: played);
    }

    test('measures output + air + input latency', () {
      final r = record(outputLatencyMs: 30, level: 0.2);
      final result = analyzeDelay(
          probe: sweep(), playedAt: r.played, clock: r.clock, ring: r.ring, sampleRate: testSampleRate);
      expect(result.heard, isTrue);
      expect(result.delaysMs, hasLength(3));
      // 30 ms out + 1 ms of air + 12 ms in.
      expect(result.delayMs, closeTo(43, 0.5));
      expect(result.spreadMs, lessThan(0.5));
      expect(result.grade, DelayGrade.good);
    });

    test('Bluetooth-like delays are found and graded', () {
      final r = record(outputLatencyMs: 260, level: 0.05);
      final result = analyzeDelay(
          probe: sweep(), playedAt: r.played, clock: r.clock, ring: r.ring, sampleRate: testSampleRate);
      expect(result.delayMs, closeTo(273, 0.5));
      expect(result.grade, DelayGrade.fair);
    });

    test('nothing heard (headphones, muted speaker)', () {
      final r = record(outputLatencyMs: 30, level: 0.2, heard: false);
      final result = analyzeDelay(
          probe: sweep(), playedAt: r.played, clock: r.clock, ring: r.ring, sampleRate: testSampleRate);
      expect(result.heard, isFalse);
      expect(result.delayMs, isNull);
      expect(result.grade, isNull);
    });
  });

  group('MicAnalyzer', () {
    Float32List tone(double amplitude, {int n = 2048}) =>
        Float32List.fromList([for (var i = 0; i < n; i++) amplitude * sin(2 * pi * 440 * i / testSampleRate)]);

    test('digital zeros are a silent (muted or blocked) microphone', () {
      final mic = MicAnalyzer();
      var reading = MicReading.quiet;
      for (var i = 0; i < 40; i++) {
        reading = mic.add(Float32List(2048), i * 42667);
      }
      expect(reading.silent, isTrue);
      expect(reading.hearing, isFalse);
    });

    test('room noise is the background; a voice is heard above it', () {
      final rnd = Random(1);
      final mic = MicAnalyzer();
      var reading = MicReading.quiet;
      var at = 0;
      for (var i = 0; i < 60; i++) {
        reading = mic.add(_noise(2048, 0.003, rnd), at += 42667);
      }
      expect(reading.silent, isFalse);
      expect(reading.hearing, isFalse);
      expect(reading.noiseDb, closeTo(-55, 3));
      for (var i = 0; i < 5; i++) {
        reading = mic.add(tone(0.2), at += 42667);
      }
      expect(reading.hearing, isTrue);
      expect(reading.levelDb, closeTo(-17, 1));
      expect(reading.meter, closeTo(43 / 60, 0.02));
      expect(reading.noiseDb, lessThan(-50), reason: 'a short voice does not lift the floor');
      // Hearing fades once the voice stops.
      for (var i = 0; i < 40; i++) {
        reading = mic.add(_noise(2048, 0.003, rnd), at += 42667);
      }
      expect(reading.hearing, isFalse);
    });

    test('full-scale peaks are clipping', () {
      final mic = MicAnalyzer();
      expect(mic.add(tone(1.0), 0).clipping, isTrue);
    });
  });

  test('WAV header and samples', () {
    final wav = wav16(Float32List.fromList([0, 0.5, -1, 2]), 48000);
    final view = ByteData.sublistView(wav);
    expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
    expect(view.getUint32(24, Endian.little), 48000);
    expect(view.getUint32(40, Endian.little), 8);
    expect([for (var i = 0; i < 4; i++) view.getInt16(44 + i * 2, Endian.little)], [0, 16384, -32767, 32767]);
  });

  test('SampleRing keeps the latest samples by index', () {
    final ring = SampleRing(5);
    ring.add(Float32List.fromList([1, 2, 3, 4, 5, 6, 7]));
    expect(ring.start, 2);
    expect(ring.end, 7);
    expect(ring.slice(1, 9), [0, 3, 4, 5, 6, 7, 0, 0]);
  });

  test('the test sounds stay inside full scale', () {
    for (final s in [chime(), sweep()]) {
      expect(s.every((v) => v.abs() <= 0.71), isTrue);
    }
    expect(envelope(chime(), 1440).first, greaterThan(0.05));
    expect(envelope(chime(), 1440).last, lessThan(0.02));
  });
}
