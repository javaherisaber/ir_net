import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_recorder/flutter_recorder.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:ir_net/data/call_devices.dart';

import 'audio_signal.dart';
import 'media_access.dart';
import 'audio_devices_stub.dart' if (dart.library.ffi) 'audio_devices_native.dart';

/// One chunk of microphone samples (mono, [testSampleRate]) and when it
/// reached the app, on [DeviceAudio.nowMicros]'s clock.
class AudioChunk {
  const AudioChunk(this.samples, this.atMicros);
  final Float32List samples;
  final int atMicros;
}

/// The microphone or speaker can't be used; [blocked] when the system's
/// privacy settings refused it.
class AudioUnavailable implements Exception {
  const AudioUnavailable(this.message, {this.blocked = false});
  final String message;
  final bool blocked;

  @override
  String toString() => message;
}

/// A sound loaded for the speaker, playable more than once.
abstract class LoadedSound {
  Duration get duration;
}

/// A sound that started playing at [startedMicros] (app clock, taken just
/// before the engine was told to start it).
class PlayingSound {
  const PlayingSound(this.startedMicros, this.duration);
  final int startedMicros;
  final Duration duration;
}

/// Microphone capture and speaker playback for the device checks.
abstract class DeviceAudio {
  /// Monotonic app clock (µs) that chunks and playback starts are timed on.
  int get nowMicros;

  /// Why the microphone and speaker checks can't run here, or null.
  String? get unsupportedReason;

  Future<List<MediaDevice>> microphones();
  Future<List<MediaDevice>> speakers();

  /// Captures [device] (null: the system default). Throws [AudioUnavailable].
  Future<void> startMic(MediaDevice? device);
  Stream<AudioChunk> get chunks;
  Future<void> stopMic();

  /// Plays on [device] from now on (null: the system default).
  /// Throws [AudioUnavailable].
  Future<void> openSpeaker(MediaDevice? device);
  Future<LoadedSound> load(Float32List samples);
  Future<PlayingSound> play(LoadedSound sound);
  Future<void> unload(LoadedSound sound);

  /// Stops whatever is playing.
  Future<void> stopSounds();
  Future<void> closeSpeaker();

  /// [speaker]'s volume and mute (null: the default one), or null where
  /// the system doesn't say.
  Future<OutputLevel?> outputLevel(MediaDevice? speaker);
}

/// [DeviceAudio] over miniaudio: flutter_recorder captures, flutter_soloud
/// plays. On desktops both list every device the system has (CoreAudio,
/// WASAPI, ALSA / PulseAudio). Phones aren't listed through them: they get
/// one device per direction, the system's route (headset, Bluetooth,
/// built-in).
class MiniaudioDeviceAudio implements DeviceAudio {
  MiniaudioDeviceAudio({MediaAccess access = const MediaAccess()}) : _access = access;

  final MediaAccess _access;
  final _clock = Stopwatch()..start();
  final _chunks = StreamController<AudioChunk>.broadcast();
  StreamSubscription<AudioDataContainer>? _sub;
  int _loads = 0;

  static bool get _phone =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  @override
  int get nowMicros => _clock.elapsedMicroseconds;

  @override
  String? get unsupportedReason =>
      kIsWeb ? 'Microphone and speaker checks need the desktop or mobile app.' : null;

  @override
  Stream<AudioChunk> get chunks => _chunks.stream;

  @override
  Future<List<MediaDevice>> microphones() async {
    if (unsupportedReason != null) return const [];
    // Not through miniaudio on phones. Its Android backend has no device
    // list and reports a microphone only if a recording stream opens, which
    // Android refuses until IRNet has the microphone permission. That is
    // asked for when the check opens the microphone, so the list stayed
    // empty ("No microphone found") and nothing ever asked. With the
    // permission, the probe would turn the microphone on at every refresh.
    if (_phone) {
      return [_routeDevice(DeviceKind.microphone, (await _access.audioRoute()).input ?? 'Phone microphone')];
    }
    final List<CaptureDevice> list;
    try {
      list = await listCaptureDevices();
    } catch (e) {
      debugPrint('Listing microphones failed: $e');
      return const [];
    }
    return [
      for (final d in list)
        MediaDevice(kind: DeviceKind.microphone, id: '${d.id}', name: d.name.trim(), isDefault: d.isDefault),
    ];
  }

  /// Phones open one microphone and one speaker, the system's current route
  /// (built-in, headset, Bluetooth), which follows what's plugged in by itself.
  static MediaDevice _routeDevice(DeviceKind kind, String name) => MediaDevice(
        kind: kind,
        id: MediaDevice.systemRoute,
        name: name,
        isDefault: true,
        detail: 'Follows the phone\'s audio route',
      );

  @override
  Future<List<MediaDevice>> speakers() async {
    if (unsupportedReason != null) return const [];
    // Phones: the route, without miniaudio's probe, which opens and closes a
    // playback and a recording stream on every refresh (see [microphones]).
    if (_phone) {
      return [_routeDevice(DeviceKind.speaker, (await _access.audioRoute()).output ?? 'Phone speaker')];
    }
    final List<PlaybackDevice?> slots;
    try {
      slots = await listPlaybackDevices();
    } catch (e) {
      debugPrint('Listing speakers failed: $e');
      return const [];
    }
    return mergeOutputs(slots, await _access.outputs());
  }

  /// SoLoud's [slots] (null where it dropped a device) with the devices it
  /// dropped put back from the system's own list of outputs ([system], in
  /// the same order; macOS only), when that list agrees with every name
  /// SoLoud gave. Otherwise the dropped ones stay out, as SoLoud intends
  /// (on Linux they can be junk entries).
  @visibleForTesting
  static List<MediaDevice> mergeOutputs(List<PlaybackDevice?> slots, List<({String name, bool isDefault})>? system) {
    final agrees = system != null &&
        system.length >= slots.length &&
        [for (final (i, d) in slots.indexed) d == null || d.name.trim() == system[i].name.trim()].every((ok) => ok);
    final devices = <MediaDevice>[];
    for (var i = 0; i < (agrees ? system.length : slots.length); i++) {
      final listed = i < slots.length ? slots[i] : null;
      if (listed == null && !agrees) continue;
      devices.add(MediaDevice(
        kind: DeviceKind.speaker,
        id: '$i',
        name: listed?.name.trim() ?? system![i].name.trim(),
        isDefault: agrees ? system[i].isDefault : listed!.isDefault,
      ));
    }
    return devices;
  }

  @override
  Future<void> startMic(MediaDevice? device) async {
    await stopMic();
    final permission = await _access.permission(DeviceKind.microphone, request: true);
    if (permission == MediaPermission.denied || permission == MediaPermission.restricted) {
      throw const AudioUnavailable('IRNet isn\'t allowed to use the microphone', blocked: true);
    }
    await _access.prepareAudio();
    final recorder = Recorder.instance;
    try {
      await recorder.init(
        deviceID: device == null ? -1 : int.tryParse(device.id) ?? -1,
        format: PCMFormat.f32le,
        sampleRate: testSampleRate,
        channels: RecorderChannels.mono,
      );
      recorder.start();
      recorder.startStreamingData();
    } catch (e) {
      try {
        recorder.deinit();
      } catch (_) {}
      // Windows refuses through the device itself (Settings > Privacy).
      final denied = '$e'.toLowerCase().contains('denied');
      throw AudioUnavailable(
        denied ? 'IRNet isn\'t allowed to use the microphone' : 'The microphone didn\'t open: ${_reason(e)}',
        blocked: denied,
      );
    }
    _sub = recorder.uint8ListStream.listen((data) {
      final at = nowMicros;
      final raw = data.rawData;
      // The stream reuses its buffer: copy the samples out.
      final samples = Float32List(raw.length ~/ 4);
      samples.buffer.asUint8List().setRange(0, samples.length * 4, raw);
      _chunks.add(AudioChunk(samples, at));
    });
  }

  @override
  Future<void> stopMic() async {
    await _sub?.cancel();
    _sub = null;
    final recorder = Recorder.instance;
    try {
      if (recorder.isDeviceInitialized()) {
        recorder.stopStreamingData();
        recorder.deinit();
      }
    } catch (e) {
      debugPrint('Closing the microphone failed: $e');
    }
  }

  @override
  Future<void> openSpeaker(MediaDevice? device) async {
    final soloud = SoLoud.instance;
    try {
      // Opened by its id (its place in miniaudio's list), as listed; a
      // phone's route opens the default.
      final id = device == null ? null : int.tryParse(device.id);
      // SoLoud makes these only from its own list, which can miss devices.
      // ignore: invalid_use_of_internal_member
      final target = id == null ? null : PlaybackDevice(id, device!.isDefault, device.name);
      if (soloud.isInitialized) {
        soloud.changeDevice(newDevice: target);
      } else {
        await _access.prepareAudio();
        // 1024 frames: a call app's buffering, so the delay check measures
        // what a call would get.
        await soloud.init(device: target, sampleRate: testSampleRate, bufferSize: 1024);
      }
    } catch (e) {
      throw AudioUnavailable('The speaker didn\'t open: ${_reason(e)}');
    }
  }

  @override
  Future<LoadedSound> load(Float32List samples) async {
    final source = await SoLoud.instance.loadMem('irnet-check-${_loads++}.wav', wav16(samples, testSampleRate));
    return _SoloudSound(source, Duration(microseconds: samples.length * 1000000 ~/ testSampleRate));
  }

  @override
  Future<PlayingSound> play(LoadedSound sound) async {
    final s = sound as _SoloudSound;
    final at = nowMicros;
    await SoLoud.instance.play(s.source);
    return PlayingSound(at, s.duration);
  }

  @override
  Future<void> unload(LoadedSound sound) async {
    if (!SoLoud.instance.isInitialized) return;
    await SoLoud.instance.disposeSource((sound as _SoloudSound).source);
  }

  @override
  Future<void> stopSounds() async {
    if (!SoLoud.instance.isInitialized) return;
    await SoLoud.instance.disposeAllSources();
  }

  @override
  Future<void> closeSpeaker() async {
    if (!SoLoud.instance.isInitialized) return;
    await SoLoud.instance.disposeAllSources();
    SoLoud.instance.deinit();
    await _access.releaseAudio();
  }

  @override
  Future<OutputLevel?> outputLevel(MediaDevice? speaker) => _access.outputLevel(_phone ? null : speaker?.name);

  static String _reason(Object e) {
    final text = e.toString();
    return text.length > 160 ? '${text.substring(0, 160)}…' : text;
  }
}

class _SoloudSound implements LoadedSound {
  _SoloudSound(this.source, this.duration);
  final AudioSource source;

  @override
  final Duration duration;
}
