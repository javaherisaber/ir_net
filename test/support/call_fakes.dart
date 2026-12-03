import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:ir_net/utils/audio_signal.dart';
import 'package:ir_net/utils/call_tester.dart';
import 'package:ir_net/utils/device_audio.dart';
import 'package:ir_net/utils/device_camera.dart';

const builtInMic = MediaDevice(
    kind: DeviceKind.microphone, id: '0', name: 'MacBook Pro Microphone', isDefault: true, detail: 'System default');
const headsetMic = MediaDevice(kind: DeviceKind.microphone, id: '1', name: 'Jabra Evolve2 65');
const builtInSpeaker = MediaDevice(
    kind: DeviceKind.speaker, id: '0', name: 'MacBook Pro Speakers', isDefault: true, detail: 'System default');
const headsetSpeaker = MediaDevice(kind: DeviceKind.speaker, id: '1', name: 'Jabra Evolve2 65');
const faceTime = MediaDevice(
    kind: DeviceKind.camera, id: 'cam-0', name: 'FaceTime HD Camera', isDefault: true, detail: 'Built-in');
const webcam = MediaDevice(kind: DeviceKind.camera, id: 'cam-1', name: 'Logitech C920', detail: 'External');

/// A microphone and speaker with no hardware. With [micros] (a fake clock)
/// the microphone delivers a [chunk] of faint noise at a time, [inputLatency]
/// after it was "captured", and hears what the speaker plays [echo] later;
/// without it the microphone opens but stays quiet.
class FakeDeviceAudio implements DeviceAudio {
  FakeDeviceAudio({
    List<MediaDevice>? microphones,
    List<MediaDevice>? speakers,
    this.micros,
    this.echo = const Duration(milliseconds: 30),
    this.echoLevel = 0.1,
    this.noise = 0.004,
    this.chunk = const Duration(milliseconds: 20),
    this.inputLatency = const Duration(milliseconds: 10),
  })  : mics = microphones ?? [builtInMic, headsetMic],
        outputs = speakers ?? [builtInSpeaker, headsetSpeaker];

  List<MediaDevice> mics;
  List<MediaDevice> outputs;
  final int Function()? micros;

  /// From the speaker to the microphone (null: the microphone doesn't hear
  /// the speaker, as with headphones).
  Duration? echo;
  final double echoLevel;
  final double noise;
  final Duration chunk;
  final Duration inputLatency;

  /// Thrown by [startMic] / [openSpeaker] while set.
  AudioUnavailable? micError;
  AudioUnavailable? speakerError;

  /// [startMic] waits for this first, as for the system's permission prompt.
  Future<void>? micPrompt;

  /// Every call that opened or closed a device, in order.
  final log = <String>[];
  MediaDevice? micOpen;
  MediaDevice? speakerOpen;
  final played = <Float32List>[];

  final _chunks = StreamController<AudioChunk>.broadcast(sync: true);
  final _sounds = <(int, Float32List)>[];
  final _watch = Stopwatch()..start();
  Timer? _timer;
  int _micStart = 0;
  int _captured = 0;
  int _seed = 1;

  @override
  int get nowMicros => micros?.call() ?? _watch.elapsedMicroseconds;

  @override
  String? get unsupportedReason => null;

  @override
  Future<List<MediaDevice>> microphones() async => mics;

  @override
  Future<List<MediaDevice>> speakers() async => outputs;

  @override
  Stream<AudioChunk> get chunks => _chunks.stream;

  @override
  Future<void> startMic(MediaDevice? device) async {
    await micPrompt;
    log.add('mic ${device?.name}');
    if (micError != null) throw micError!;
    micOpen = device;
    _timer?.cancel();
    _micStart = nowMicros;
    _captured = 0;
    if (micros != null) _timer = Timer.periodic(chunk, (_) => _deliver());
  }

  void _deliver() {
    final capturedBy = nowMicros - inputLatency.inMicroseconds - _micStart;
    final total = capturedBy * testSampleRate ~/ 1000000;
    if (total <= _captured) return;
    final out = Float32List(total - _captured);
    for (var i = 0; i < out.length; i++) {
      final n = _captured + i;
      final t = _micStart + n * 1000000 / testSampleRate;
      _seed = (_seed * 1103515245 + 12345) & 0x7fffffff;
      var v = noise * (_seed / 0x3fffffff - 1);
      final echo = this.echo;
      if (echo != null) {
        for (final (start, samples) in _sounds) {
          final k = ((t - start - echo.inMicroseconds) * testSampleRate / 1000000).round();
          if (k >= 0 && k < samples.length) v += echoLevel * samples[k];
        }
      }
      out[i] = v;
    }
    _captured = total;
    _chunks.add(AudioChunk(out, nowMicros));
  }

  @override
  Future<void> stopMic() async {
    if (micOpen != null) log.add('stopMic');
    _timer?.cancel();
    _timer = null;
    micOpen = null;
  }

  @override
  Future<void> openSpeaker(MediaDevice? device) async {
    log.add('speaker ${device?.name}');
    if (speakerError != null) throw speakerError!;
    speakerOpen = device;
  }

  @override
  Future<LoadedSound> load(Float32List samples) async => _FakeSound(samples);

  @override
  Future<PlayingSound> play(LoadedSound sound) async {
    final samples = (sound as _FakeSound).samples;
    final at = nowMicros;
    played.add(samples);
    _sounds.add((at, samples));
    return PlayingSound(at, sound.duration);
  }

  @override
  Future<void> unload(LoadedSound sound) async {}

  @override
  Future<void> stopSounds() async => _sounds.clear();

  @override
  Future<void> closeSpeaker() async {
    if (speakerOpen != null) log.add('closeSpeaker');
    speakerOpen = null;
    _sounds.clear();
  }

  /// What [outputLevel] says (null: the system doesn't say).
  OutputLevel? level;

  @override
  Future<OutputLevel?> outputLevel(MediaDevice? speaker) async => level;
}

class _FakeSound implements LoadedSound {
  _FakeSound(this.samples);
  final Float32List samples;

  @override
  Duration get duration => Duration(microseconds: samples.length * 1000000 ~/ testSampleRate);
}

/// Cameras with no hardware: [open] gives a still "preview".
class FakeDeviceCamera implements DeviceCamera {
  FakeDeviceCamera({List<MediaDevice>? cameras}) : list = cameras ?? [faceTime, webcam];

  List<MediaDevice> list;

  /// Thrown by [open] while set.
  CameraUnavailable? error;
  final opened = <String>[];
  final sessions = <FakeCameraSession>[];

  int get openNow => sessions.where((s) => !s.closed).length;

  @override
  String? get unsupportedReason => null;

  @override
  bool get canPreview => true;

  @override
  Future<List<MediaDevice>> cameras() async => list;

  @override
  Future<CameraSession> open(MediaDevice camera) async {
    opened.add(camera.name);
    if (error != null) throw error!;
    final session = FakeCameraSession(camera);
    sessions.add(session);
    return session;
  }
}

class FakeCameraSession implements CameraSession {
  FakeCameraSession(this.camera);

  @override
  final MediaDevice camera;
  bool closed = false;

  @override
  Duration get startup => const Duration(milliseconds: 420);

  @override
  double get aspectRatio => 16 / 9;

  @override
  bool get frontFacing => true;

  @override
  final ValueNotifier<CameraStats> stats =
      ValueNotifier(const CameraStats(width: 1280, height: 720, fps: 30, delayMs: 38));

  @override
  Widget preview() => const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xFF3B4F63), Color(0xFF1C2530)]),
        ),
        child: Center(child: Icon(Icons.person, size: 420, color: Color(0xFF8DA2B5))),
      );

  @override
  Future<void> close() async => closed = true;
}

/// A STUN server on a scripted path, for the call monitor: [rttMs] of a
/// packet's sequence number, or null to lose it.
class ScriptedCallTester extends CallTester {
  ScriptedCallTester(this.rttMs);
  final double? Function(int seq) rttMs;
  int sent = 0;
  bool closed = false;

  @override
  Future<CallPath> openPath() async {
    final replies = StreamController<Uint8List>();
    return CallPath(
      send: (bytes) {
        sent++;
        final seq = ByteData.sublistView(bytes).getUint32(8);
        final rtt = rttMs(seq);
        if (rtt != null) {
          // A Binding success response with the request's transaction id.
          final reply = Uint8List(20);
          final view = ByteData.sublistView(reply);
          view.setUint16(0, 0x0101);
          view.setUint32(4, 0x2112A442);
          reply.setRange(8, 20, bytes, 8);
          Timer(Duration(microseconds: (rtt * 1000).round()), () {
            if (!replies.isClosed) replies.add(reply);
          });
        }
        return bytes.length;
      },
      datagrams: replies.stream,
      close: () {
        closed = true;
        replies.close();
      },
    );
  }
}
