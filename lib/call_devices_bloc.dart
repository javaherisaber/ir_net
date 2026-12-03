import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import 'data/call_devices.dart';
import 'data/shared_preferences.dart';
import 'utils/audio_signal.dart';
import 'utils/device_audio.dart';
import 'utils/device_camera.dart';
import 'utils/media_access.dart';

/// A microphone, speaker or camera check: where it stands and why.
class DeviceCheck {
  const DeviceCheck([this.status = DeviceStatus.off, this.error]);
  final DeviceStatus status;
  final String? error;
}

/// The camera check, with the open preview.
class CameraCheck extends DeviceCheck {
  const CameraCheck([super.status, super.error, this.session]);
  final CameraSession? session;
}

/// The checks that use the speaker; one runs at a time.
enum SoundCheck { testSound, playback, delay }

/// Where "Record and play back" is.
enum PlaybackPhase { idle, recording, playing }

/// Everything the device check shows except the live levels.
class DeviceCheckState {
  const DeviceCheckState({
    this.loaded = false,
    this.microphones = const [],
    this.speakers = const [],
    this.cameras = const [],
    this.microphone,
    this.speaker,
    this.camera,
    this.mic = const DeviceCheck(),
    this.speakerCheck = const DeviceCheck(),
    this.output,
    this.cameraCheck = const CameraCheck(),
    this.cameraOn = true,
    this.mirrored = true,
    this.running,
    this.progress = 0,
    this.playback = PlaybackPhase.idle,
    this.heard,
    this.askHeard = false,
    this.delay,
    this.delayError,
    this.notice,
  });

  /// The device lists have been read at least once.
  final bool loaded;
  final List<MediaDevice> microphones;
  final List<MediaDevice> speakers;
  final List<MediaDevice> cameras;
  final MediaDevice? microphone;
  final MediaDevice? speaker;
  final MediaDevice? camera;
  final DeviceCheck mic;
  final DeviceCheck speakerCheck;

  /// The open speaker's volume, where the system says.
  final OutputLevel? output;
  final CameraCheck cameraCheck;
  final bool cameraOn;

  /// The self-view is shown mirrored, as in a call.
  final bool mirrored;

  /// The speaker check in progress, if any, and how far along it is (0–1).
  final SoundCheck? running;
  final double progress;
  final PlaybackPhase playback;

  /// The user's answer after the test sound, or true once the delay check
  /// heard the speaker through the microphone. Null until then.
  final bool? heard;

  /// The test sound just played: ask whether it was heard.
  final bool askHeard;

  /// The last delay check on the chosen speaker and microphone.
  final AudioDelayResult? delay;
  final String? delayError;

  /// A one-off note, e.g. that a device was unplugged.
  final String? notice;

  DeviceCheckState copyWith({
    bool? loaded,
    List<MediaDevice>? microphones,
    List<MediaDevice>? speakers,
    List<MediaDevice>? cameras,
    MediaDevice? Function()? microphone,
    MediaDevice? Function()? speaker,
    MediaDevice? Function()? camera,
    DeviceCheck? mic,
    DeviceCheck? speakerCheck,
    OutputLevel? Function()? output,
    CameraCheck? cameraCheck,
    bool? cameraOn,
    bool? mirrored,
    SoundCheck? Function()? running,
    double? progress,
    PlaybackPhase? playback,
    bool? Function()? heard,
    bool? askHeard,
    AudioDelayResult? Function()? delay,
    String? Function()? delayError,
    String? Function()? notice,
  }) =>
      DeviceCheckState(
        loaded: loaded ?? this.loaded,
        microphones: microphones ?? this.microphones,
        speakers: speakers ?? this.speakers,
        cameras: cameras ?? this.cameras,
        microphone: microphone == null ? this.microphone : microphone(),
        speaker: speaker == null ? this.speaker : speaker(),
        camera: camera == null ? this.camera : camera(),
        mic: mic ?? this.mic,
        speakerCheck: speakerCheck ?? this.speakerCheck,
        output: output == null ? this.output : output(),
        cameraCheck: cameraCheck ?? this.cameraCheck,
        cameraOn: cameraOn ?? this.cameraOn,
        mirrored: mirrored ?? this.mirrored,
        running: running == null ? this.running : running(),
        progress: progress ?? this.progress,
        playback: playback ?? this.playback,
        heard: heard == null ? this.heard : heard(),
        askHeard: askHeard ?? this.askHeard,
        delay: delay == null ? this.delay : delay(),
        delayError: delayError == null ? this.delayError : delayError(),
        notice: notice == null ? this.notice : notice(),
      );

  List<MediaDevice> devicesOf(DeviceKind kind) => switch (kind) {
        DeviceKind.microphone => microphones,
        DeviceKind.speaker => speakers,
        DeviceKind.camera => cameras,
      };

  MediaDevice? selectedOf(DeviceKind kind) => switch (kind) {
        DeviceKind.microphone => microphone,
        DeviceKind.speaker => speaker,
        DeviceKind.camera => camera,
      };

  DeviceCheck checkOf(DeviceKind kind) => switch (kind) {
        DeviceKind.microphone => mic,
        DeviceKind.speaker => speakerCheck,
        DeviceKind.camera => cameraCheck,
      };
}

/// The Call quality section's device check: lists the microphones, speakers
/// and cameras, keeps the chosen ones open while the check is on screen, and
/// runs the checks (test sound, record and play back, speaker → microphone
/// delay, camera preview).
class CallDevicesBloc {
  CallDevicesBloc({
    DeviceAudio? audio,
    DeviceCamera? camera,
    MediaAccess access = const MediaAccess(),
    this.refreshEvery = const Duration(seconds: 4),
  })  : audio = audio ?? MiniaudioDeviceAudio(access: access),
        camera = camera ?? platformCamera(),
        _access = access;

  final DeviceAudio audio;
  final DeviceCamera camera;
  final MediaAccess _access;

  /// How often the device lists are read again while the check is open, so
  /// devices plugged in or out show up.
  final Duration refreshEvery;

  /// Sweeps the delay check plays, and the gap between them.
  static const delayProbes = 4;
  static const probeGap = Duration(milliseconds: 900);

  /// How long "Record and play back" records.
  static const playbackLength = Duration(seconds: 5);

  final _state = BehaviorSubject<DeviceCheckState>.seeded(const DeviceCheckState());
  final _mic = BehaviorSubject<MicReading>.seeded(MicReading.quiet);
  final _speakerLevel = BehaviorSubject<double>.seeded(0);

  Stream<DeviceCheckState> get state => _state.stream;
  DeviceCheckState get value => _state.value;

  /// The microphone's level, background and health (about 20 a second).
  Stream<MicReading> get micLevel => _mic.stream;
  MicReading get micValue => _mic.value;

  /// 0–1 while something plays on the speaker.
  Stream<double> get speakerLevel => _speakerLevel.stream;

  int _users = 0;
  bool _paused = false;
  bool _disposed = false;

  /// Bumped whenever the devices close, so checks still running notice.
  int _generation = 0;
  Timer? _refresh;
  StreamSubscription<AudioChunk>? _chunkSub;
  final _analyzer = MicAnalyzer();
  final _clock = SampleClock(testSampleRate);
  final _ring = SampleRing(testSampleRate * 8);
  int? _micOpenedAt;
  List<Float32List>? _recording;
  int _recorded = 0;
  Timer? _levelTimer;

  /// The devices open now (or last tried), which the chosen ones may differ
  /// from while a sound check runs.
  MediaDevice? _micDevice;
  MediaDevice? _speakerDevice;

  /// Opening, closing and switching devices run one after another.
  Future<void> _queue = Future.value();

  Future<void> _serial(Future<void> Function() op) {
    final next = _queue.then((_) => op());
    _queue = next.catchError((Object e) => debugPrint('Device check: $e'));
    return _queue;
  }

  bool get _open => _users > 0 && !_paused && !_disposed;

  bool _alive(int generation) => _open && generation == _generation;

  void _set(DeviceCheckState state) {
    if (!_state.isClosed) _state.value = state;
  }

  // ───────────────────────────── lifecycle ─────────────────────────────

  /// The device check is on screen: open the devices. Pair with [detach].
  Future<void> attach() {
    if (_disposed || _users++ > 0) return _queue;
    _refresh = Timer.periodic(refreshEvery, (_) => refreshDevices());
    return _paused ? _queue : _serial(_start);
  }

  /// The device check left the screen: close the devices.
  Future<void> detach() {
    if (_users == 0 || --_users > 0) return _queue;
    _refresh?.cancel();
    _refresh = null;
    _generation++;
    return _serial(_stop);
  }

  /// The app went to the background: the microphone and camera close (a
  /// phone takes them away anyway, and a hidden window shouldn't listen) and
  /// open again in [resume].
  Future<void> pause() {
    if (_paused) return _queue;
    _paused = true;
    _generation++;
    return _users > 0 ? _serial(_stop) : _queue;
  }

  Future<void> resume() {
    if (!_paused) return _queue;
    _paused = false;
    return _users > 0 ? _serial(_start) : _queue;
  }

  Future<void> _start() async {
    if (!_open) return;
    final savedMic = await AppSharedPreferences.callDevice('microphone');
    final savedSpeaker = await AppSharedPreferences.callDevice('speaker');
    final savedCamera = await AppSharedPreferences.callDevice('camera');
    final savedCameraName = await AppSharedPreferences.callDevice('cameraName');
    final cameraOn = await AppSharedPreferences.callCameraOn;
    final mirror = await AppSharedPreferences.callMirror;
    final lists = await _readLists();
    _set(value.copyWith(
      loaded: true,
      microphones: lists.microphones,
      speakers: lists.speakers,
      cameras: lists.cameras,
      microphone: () => pickDevice(lists.microphones, savedName: savedMic),
      speaker: () => pickDevice(lists.speakers, savedName: savedSpeaker),
      camera: () => pickDevice(lists.cameras, savedName: savedCameraName, savedId: savedCamera),
      cameraOn: cameraOn,
      mirrored: mirror ?? true,
    ));
    // One device at a time, the speaker first since it needs no permission.
    // The first visit asks for the microphone, then the camera; nothing opens
    // while macOS waits for an answer, and the devices' synchronous openings
    // (on the thread that draws the window) don't pile up in one go.
    for (final open in [_openSpeaker, _openMic, _openCamera]) {
      if (!_open) return;
      try {
        await open();
      } catch (e) {
        debugPrint('Device check: $e');
      }
    }
  }

  Future<void> _stop() async {
    _generation++;
    _levelTimer?.cancel();
    if (!_speakerLevel.isClosed) _speakerLevel.value = 0;
    _recording = null;
    final session = value.cameraCheck.session;
    _set(value.copyWith(
      mic: const DeviceCheck(),
      speakerCheck: const DeviceCheck(),
      output: () => null,
      cameraCheck: const CameraCheck(),
      running: () => null,
      playback: PlaybackPhase.idle,
      progress: 0,
    ));
    if (!_mic.isClosed) _mic.value = MicReading.quiet;
    _micDevice = null;
    _speakerDevice = null;
    await session?.close();
    await audio.stopMic();
    // Nothing to wait for: the microphone has stopped delivering.
    unawaited(_chunkSub?.cancel());
    _chunkSub = null;
    await audio.closeSpeaker();
  }

  Future<({List<MediaDevice> microphones, List<MediaDevice> speakers, List<MediaDevice> cameras})>
      _readLists() async {
    Future<List<MediaDevice>> safe(Future<List<MediaDevice>> Function() read, String what) async {
      try {
        return await read();
      } catch (e) {
        debugPrint('Listing $what failed: $e');
        return const [];
      }
    }

    final results = await Future.wait([
      safe(audio.microphones, 'microphones'),
      safe(audio.speakers, 'speakers'),
      camera.unsupportedReason == null ? safe(camera.cameras, 'cameras') : Future.value(const <MediaDevice>[]),
    ]);
    return (microphones: results[0], speakers: results[1], cameras: results[2]);
  }

  /// The same physical audio device: miniaudio numbers devices by position,
  /// so plugging one in shifts the others' ids; a phone's route keeps its
  /// id while its name follows what's plugged in.
  static bool _sameAudio(MediaDevice? a, MediaDevice? b) =>
      a == b || (a != null && b != null && (a.name == b.name || (a.id == b.id && a.id == MediaDevice.systemRoute)));

  /// Reads the device lists again. A chosen device that was unplugged falls
  /// back to the system default, which then opens instead.
  Future<void> refreshDevices() => _serial(() async {
        if (!_open || value.running != null) return;
        final lists = await _readLists();
        if (!_open || value.running != null) return;
        final before = value;
        final mic = pickDevice(lists.microphones, savedName: before.microphone?.name, savedId: before.microphone?.id);
        final speaker = pickDevice(lists.speakers, savedName: before.speaker?.name, savedId: before.speaker?.id);
        final cam = pickDevice(lists.cameras, savedName: before.camera?.name, savedId: before.camera?.id);
        // Renumbered or renamed (phone routes) but still the same device.
        if (_sameAudio(mic, _micDevice)) _micDevice = mic;
        if (_sameAudio(speaker, _speakerDevice)) _speakerDevice = speaker;
        bool gone(MediaDevice? was, List<MediaDevice> now) =>
            was != null && was.id != MediaDevice.systemRoute && !now.any((d) => d.name == was.name);
        // A headset is one name for both its microphone and its speaker.
        final unplugged = {
          if (gone(before.microphone, lists.microphones)) before.microphone!.name,
          if (gone(before.speaker, lists.speakers)) before.speaker!.name,
          if (before.camera != null && !lists.cameras.any((d) => d.id == before.camera!.id)) before.camera!.name,
        }.toList();
        _set(value.copyWith(
          microphones: lists.microphones,
          speakers: lists.speakers,
          cameras: lists.cameras,
          microphone: () => mic,
          speaker: () => speaker,
          camera: () => cam,
          notice: unplugged.isEmpty ? null : () => '${_names(unplugged)} disconnected',
        ));
        await _ensureDevices();
        if (cam?.id != before.camera?.id && _open) await _reopenCamera();
        await _readOutput();
      });

  /// The open speaker's volume and mute, which the user may change any time.
  Future<void> _readOutput() async {
    if (!_open || value.speakerCheck.status != DeviceStatus.on) return;
    final speaker = _speakerDevice;
    final level = await audio.outputLevel(speaker);
    if (_open && speaker == _speakerDevice && level != value.output) _set(value.copyWith(output: () => level));
  }

  static String _names(List<String> names) => names.length <= 2
      ? names.join(' and ')
      : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';

  /// Opens the chosen microphone and speaker where they differ from the
  /// open ones (after a switch made while a sound check ran).
  Future<void> _ensureDevices() async {
    if (!_open || value.running != null) return;
    if (value.microphone != _micDevice) await _reopenMic();
    if (value.speaker != _speakerDevice) await _openSpeaker();
  }

  // ───────────────────────────── microphone ─────────────────────────────

  Future<void> _openMic() async {
    final device = value.microphone;
    _micDevice = device;
    final reason = audio.unsupportedReason;
    if (reason != null) {
      _set(value.copyWith(mic: DeviceCheck(DeviceStatus.unavailable, reason)));
      return;
    }
    if (device == null) {
      _set(value.copyWith(mic: const DeviceCheck(DeviceStatus.unavailable, 'No microphone found')));
      return;
    }
    _set(value.copyWith(mic: const DeviceCheck(DeviceStatus.starting)));
    _analyzer.reset();
    _clock.reset();
    _ring.reset();
    _mic.value = MicReading.quiet;
    _chunkSub ??= audio.chunks.listen(_onChunk);
    try {
      await audio.startMic(device);
      _micOpenedAt = audio.nowMicros;
      if (!_open) return;
      _set(value.copyWith(mic: const DeviceCheck(DeviceStatus.on)));
    } on AudioUnavailable catch (e) {
      _set(value.copyWith(mic: DeviceCheck(e.blocked ? DeviceStatus.blocked : DeviceStatus.failed, e.message)));
    }
  }

  Future<void> _reopenMic() async {
    await audio.stopMic();
    _set(value.copyWith(mic: const DeviceCheck()));
    _mic.value = MicReading.quiet;
    if (_open) await _openMic();
  }

  void _onChunk(AudioChunk chunk) {
    _clock.add(chunk.samples.length, chunk.atMicros);
    _ring.add(chunk.samples);
    final recording = _recording;
    if (recording != null) {
      recording.add(chunk.samples);
      _recorded += chunk.samples.length;
    }
    if (!_mic.isClosed) _mic.value = _analyzer.add(chunk.samples, chunk.atMicros);
  }

  Future<void> selectMicrophone(MediaDevice device) => _serial(() async {
        if (device == value.microphone) return;
        _set(value.copyWith(microphone: () => device, delay: () => null, delayError: () => null, notice: () => null));
        await AppSharedPreferences.setCallDevice('microphone', device.name);
        await _ensureDevices();
      });

  // ───────────────────────────── speaker ─────────────────────────────

  Future<void> _openSpeaker() async {
    final device = value.speaker;
    _speakerDevice = device;
    final reason = audio.unsupportedReason;
    if (reason != null) {
      _set(value.copyWith(speakerCheck: DeviceCheck(DeviceStatus.unavailable, reason)));
      return;
    }
    if (device == null) {
      _set(value.copyWith(speakerCheck: const DeviceCheck(DeviceStatus.unavailable, 'No speaker found')));
      return;
    }
    _set(value.copyWith(speakerCheck: const DeviceCheck(DeviceStatus.starting), output: () => null));
    try {
      await audio.openSpeaker(device);
      _set(value.copyWith(speakerCheck: const DeviceCheck(DeviceStatus.on)));
      await _readOutput();
    } on AudioUnavailable catch (e) {
      _set(value.copyWith(speakerCheck: DeviceCheck(DeviceStatus.failed, e.message)));
    }
  }

  Future<void> selectSpeaker(MediaDevice device) => _serial(() async {
        if (device == value.speaker) return;
        _set(value.copyWith(
          speaker: () => device,
          heard: () => null,
          askHeard: false,
          delay: () => null,
          delayError: () => null,
          notice: () => null,
        ));
        await AppSharedPreferences.setCallDevice('speaker', device.name);
        await _ensureDevices();
      });

  /// Plays a chime on the speaker; [answerHeard] takes the user's answer.
  Future<void> playTestSound() => _runSoundCheck(SoundCheck.testSound, (generation) async {
        final samples = chime();
        final sound = await audio.load(samples);
        try {
          _set(value.copyWith(heard: () => null, askHeard: false));
          final playing = await audio.play(sound);
          await _follow(samples, playing, generation, onProgress: (p) => _set(value.copyWith(progress: p)));
          if (_alive(generation)) _set(value.copyWith(askHeard: true));
        } finally {
          await audio.unload(sound);
        }
      });

  /// The user says whether they heard the test sound.
  void answerHeard(bool heard) => _set(value.copyWith(heard: () => heard, askHeard: false));

  /// Records [playbackLength] from the microphone, then plays it back on the
  /// speaker, so the user hears what others in a call would.
  Future<void> recordAndPlayBack() => _runSoundCheck(SoundCheck.playback, (generation) async {
        if (value.mic.status != DeviceStatus.on) return;
        final wanted = testSampleRate * playbackLength.inMicroseconds ~/ 1000000;
        _recording = [];
        _recorded = 0;
        _set(value.copyWith(playback: PlaybackPhase.recording, progress: 0));
        // Gives up 3 s late, should the microphone stop delivering.
        const step = Duration(milliseconds: 100);
        for (var waited = Duration.zero;
            _recorded < wanted && waited < playbackLength + const Duration(seconds: 3) && _alive(generation);
            waited += step) {
          await Future<void>.delayed(step);
          _set(value.copyWith(progress: (_recorded / wanted).clamp(0.0, 1.0)));
        }
        final chunks = _recording ?? const <Float32List>[];
        _recording = null;
        if (!_alive(generation) || _recorded == 0) return;
        final samples = Float32List(_recorded.clamp(0, wanted));
        var at = 0;
        for (final c in chunks) {
          final n = (samples.length - at).clamp(0, c.length);
          samples.setRange(at, at + n, c);
          at += n;
        }
        _set(value.copyWith(playback: PlaybackPhase.playing, progress: 0));
        final sound = await audio.load(samples);
        try {
          final playing = await audio.play(sound);
          await _follow(samples, playing, generation, onProgress: (p) => _set(value.copyWith(progress: p)));
        } finally {
          await audio.unload(sound);
        }
      });

  /// Plays sweeps on the speaker and finds them in what the microphone
  /// recorded: the delay the two devices add, and proof that both work.
  Future<void> measureDelay() => _runSoundCheck(SoundCheck.delay, (generation) async {
        if (value.mic.status != DeviceStatus.on) return;
        _set(value.copyWith(delay: () => null, delayError: () => null, progress: 0));
        final probe = sweep();
        final sound = await audio.load(probe);
        final played = <int>[];
        try {
          // Give a microphone that just opened time to settle.
          final opened = _micOpenedAt ?? audio.nowMicros;
          final settle = 700000 - (audio.nowMicros - opened);
          await Future<void>.delayed(Duration(microseconds: settle.clamp(150000, 700000)));
          for (var i = 0; i < delayProbes && _alive(generation); i++) {
            played.add((await audio.play(sound)).startedMicros);
            _set(value.copyWith(progress: (i + 1) / (delayProbes + 1)));
            await Future<void>.delayed(probeGap);
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
        } finally {
          await audio.unload(sound);
        }
        if (!_alive(generation) || played.length < delayProbes) return;
        final result = analyzeDelay(
          probe: probe,
          playedAt: played,
          clock: _clock,
          ring: _ring,
          sampleRate: testSampleRate,
          clockSince: (_micOpenedAt ?? 0) + 500000,
          speaker: value.speaker?.name,
          microphone: value.microphone?.name,
        );
        _set(value.copyWith(
          delay: () => result,
          heard: result.heard ? () => true : null,
          askHeard: result.heard ? false : null,
          progress: 1,
        ));
      });

  Future<void> _runSoundCheck(SoundCheck check, Future<void> Function(int generation) run) async {
    if (value.running != null || !_open) return;
    final generation = _generation;
    _set(value.copyWith(running: () => check, progress: 0));
    try {
      // The speaker failed earlier (busy, unplugged): try it again.
      if (value.speakerCheck.status != DeviceStatus.on) await _serial(_openSpeaker);
      // Turned up just now? The note under the button should know.
      await _readOutput();
      if (value.speakerCheck.status == DeviceStatus.on && _alive(generation)) await run(generation);
    } on AudioUnavailable catch (e) {
      _set(value.copyWith(
        speakerCheck: DeviceCheck(DeviceStatus.failed, e.message),
        delayError: check == SoundCheck.delay ? () => e.message : null,
      ));
    } catch (e) {
      debugPrint('Sound check failed: $e');
      if (check == SoundCheck.delay) _set(value.copyWith(delayError: () => 'The delay check failed: $e'));
    } finally {
      _recording = null;
      _levelTimer?.cancel();
      if (!_speakerLevel.isClosed) _speakerLevel.value = 0;
      _set(value.copyWith(running: () => null, playback: PlaybackPhase.idle));
      // A microphone or speaker chosen during the check opens now.
      unawaited(_serial(_ensureDevices));
    }
  }

  /// Moves the speaker meter with [samples] while they play, then returns.
  Future<void> _follow(Float32List samples, PlayingSound playing, int generation,
      {void Function(double)? onProgress}) async {
    const frame = Duration(milliseconds: 30);
    final levels = envelope(samples, testSampleRate * frame.inMicroseconds ~/ 1000000);
    final done = Completer<void>();
    _levelTimer?.cancel();
    _levelTimer = Timer.periodic(frame, (timer) {
      final elapsed = audio.nowMicros - playing.startedMicros;
      final i = elapsed ~/ frame.inMicroseconds;
      if (i >= levels.length || !_alive(generation)) {
        timer.cancel();
        if (!_speakerLevel.isClosed) _speakerLevel.value = 0;
        onProgress?.call(1);
        if (!done.isCompleted) done.complete();
        return;
      }
      if (!_speakerLevel.isClosed) _speakerLevel.value = ((toDb(levels[i]) + 50) / 50).clamp(0.0, 1.0);
      onProgress?.call((elapsed / playing.duration.inMicroseconds).clamp(0.0, 1.0));
    });
    await done.future;
  }

  // ───────────────────────────── camera ─────────────────────────────

  Future<void> _openCamera() async {
    if (!value.cameraOn) {
      _set(value.copyWith(cameraCheck: const CameraCheck()));
      return;
    }
    final reason = camera.unsupportedReason;
    if (reason != null) {
      _set(value.copyWith(cameraCheck: CameraCheck(DeviceStatus.unavailable, reason)));
      return;
    }
    final device = value.camera;
    if (device == null) {
      _set(value.copyWith(cameraCheck: const CameraCheck(DeviceStatus.unavailable, 'No camera found')));
      return;
    }
    if (!camera.canPreview) {
      _set(value.copyWith(
          cameraCheck: const CameraCheck(DeviceStatus.unavailable, 'Camera previews aren\'t available on Linux yet')));
      return;
    }
    _set(value.copyWith(cameraCheck: const CameraCheck(DeviceStatus.starting)));
    try {
      final session = await camera.open(device);
      // Closed, turned off or switched while it opened.
      if (!_open || !value.cameraOn || value.camera?.id != device.id) {
        await session.close();
        return;
      }
      _set(value.copyWith(cameraCheck: CameraCheck(DeviceStatus.on, null, session)));
    } on CameraUnavailable catch (e) {
      _set(value.copyWith(cameraCheck: CameraCheck(e.blocked ? DeviceStatus.blocked : DeviceStatus.failed, e.message)));
    } catch (e) {
      _set(value.copyWith(cameraCheck: CameraCheck(DeviceStatus.failed, 'The camera didn\'t open: $e')));
    }
  }

  Future<void> _reopenCamera() async {
    final session = value.cameraCheck.session;
    _set(value.copyWith(cameraCheck: const CameraCheck()));
    await session?.close();
    if (_open) await _openCamera();
  }

  Future<void> selectCamera(MediaDevice device) => _serial(() async {
        if (device == value.camera && value.cameraOn) return;
        _set(value.copyWith(camera: () => device, cameraOn: true, notice: () => null));
        await AppSharedPreferences.setCallDevice('camera', device.id);
        await AppSharedPreferences.setCallDevice('cameraName', device.name);
        await AppSharedPreferences.setCallCameraOn(true);
        await _reopenCamera();
      });

  Future<void> setCameraOn(bool on) => _serial(() async {
        if (on == value.cameraOn) return;
        _set(value.copyWith(cameraOn: on));
        await AppSharedPreferences.setCallCameraOn(on);
        await _reopenCamera();
      });

  Future<void> setMirrored(bool mirrored) async {
    _set(value.copyWith(mirrored: mirrored));
    await AppSharedPreferences.setCallMirror(mirrored);
  }

  /// Tries a device again (after access was granted, or it was freed).
  Future<void> retry(DeviceKind kind) => _serial(() async {
        if (!_open) return;
        switch (kind) {
          case DeviceKind.microphone:
            if (value.running == null) await _reopenMic();
          case DeviceKind.speaker:
            if (value.running == null) await _openSpeaker();
          case DeviceKind.camera:
            await _reopenCamera();
        }
      });

  Future<bool> openPrivacySettings(DeviceKind kind) => _access.openSettings(kind);

  void dismissNotice() => _set(value.copyWith(notice: () => null));

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _refresh?.cancel();
    _generation++;
    await _serial(_stop);
    await _state.close();
    await _mic.close();
    await _speakerLevel.close();
  }
}
