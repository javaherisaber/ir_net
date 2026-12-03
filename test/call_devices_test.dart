import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_soloud/flutter_soloud.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/call_devices_bloc.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/utils/device_audio.dart';
import 'package:ir_net/utils/device_camera.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/call_fakes.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppSharedPreferences.resetCache();
  });

  ({CallDevicesBloc devices, FakeDeviceAudio audio, FakeDeviceCamera camera}) open(FakeAsync async,
      {FakeDeviceAudio? audio, FakeDeviceCamera? camera}) {
    audio ??= FakeDeviceAudio(micros: () => async.elapsed.inMicroseconds);
    camera ??= FakeDeviceCamera();
    final devices = CallDevicesBloc(audio: audio, camera: camera);
    devices.attach();
    async.flushMicrotasks();
    return (devices: devices, audio: audio, camera: camera);
  }

  void close(FakeAsync async, CallDevicesBloc devices) {
    devices.dispose();
    async.flushMicrotasks();
  }

  test('opening the check opens the default devices; leaving closes them', () {
    fakeAsync((async) {
      final (:devices, :audio, :camera) = open(async);
      final s = devices.value;
      expect(s.loaded, isTrue);
      expect(s.microphones, [builtInMic, headsetMic]);
      expect(s.cameras, [faceTime, webcam]);
      expect([s.microphone, s.speaker, s.camera], [builtInMic, builtInSpeaker, faceTime]);
      expect([s.mic.status, s.speakerCheck.status, s.cameraCheck.status], everyElement(DeviceStatus.on));
      expect(s.cameraCheck.session!.camera, faceTime);
      expect(audio.micOpen, builtInMic);
      expect(audio.speakerOpen, builtInSpeaker);

      async.elapse(const Duration(seconds: 1));
      expect(devices.micValue.levelDb, inInclusiveRange(-60, -40), reason: 'the room\'s faint noise');
      expect(devices.micValue.silent, isFalse);

      devices.detach();
      async.flushMicrotasks();
      expect(audio.micOpen, isNull);
      expect(audio.speakerOpen, isNull);
      expect(camera.openNow, 0);
      expect(devices.value.mic.status, DeviceStatus.off);
      expect(devices.value.cameraCheck.session, isNull);
      close(async, devices);
    });
  });

  test('nothing else opens while the microphone permission prompt waits', () {
    fakeAsync((async) {
      final prompt = Completer<void>();
      final audio = FakeDeviceAudio(micros: () => async.elapsed.inMicroseconds)..micPrompt = prompt.future;
      final (:devices, audio: _, :camera) = open(async, audio: audio);
      expect(audio.log, ['speaker MacBook Pro Speakers']);
      expect(devices.value.speakerCheck.status, DeviceStatus.on);
      expect(devices.value.mic.status, DeviceStatus.starting);
      expect(camera.opened, isEmpty);

      prompt.complete();
      async.flushMicrotasks();
      expect(audio.log, ['speaker MacBook Pro Speakers', 'mic MacBook Pro Microphone']);
      expect(camera.opened, ['FaceTime HD Camera']);
      expect(devices.value.cameraCheck.status, DeviceStatus.on);
      close(async, devices);
    });
  });

  test('a chosen device opens at once and is chosen again next time', () {
    fakeAsync((async) {
      final (:devices, :audio, :camera) = open(async);
      devices.selectMicrophone(headsetMic);
      devices.selectSpeaker(headsetSpeaker);
      devices.selectCamera(webcam);
      async.flushMicrotasks();
      expect(audio.micOpen, headsetMic);
      expect(audio.speakerOpen, headsetSpeaker);
      // One device at a time, the speaker first (it needs no permission).
      expect(audio.log, ['speaker MacBook Pro Speakers', 'mic MacBook Pro Microphone', 'stopMic',
          'mic Jabra Evolve2 65', 'speaker Jabra Evolve2 65']);
      expect(camera.opened, ['FaceTime HD Camera', 'Logitech C920']);
      expect(camera.openNow, 1);
      expect(devices.value.cameraCheck.session!.camera, webcam);
      close(async, devices);

      // Audio devices are renumbered as they come and go: matched by name.
      final next = FakeDeviceAudio(
        microphones: [builtInMic, const MediaDevice(kind: DeviceKind.microphone, id: '7', name: 'Jabra Evolve2 65')],
      );
      final again = open(async, audio: next);
      expect(again.devices.value.microphone!.id, '7');
      expect(again.devices.value.speaker, headsetSpeaker);
      expect(again.devices.value.camera, webcam);
      close(async, again.devices);
    });
  });

  test('an unplugged headset says so once and falls back to the default devices', () {
    fakeAsync((async) {
      final (:devices, :audio, :camera) = open(async);
      devices.selectMicrophone(headsetMic);
      devices.selectSpeaker(headsetSpeaker);
      async.flushMicrotasks();

      audio.mics = [builtInMic];
      audio.outputs = [builtInSpeaker];
      async.elapse(const Duration(seconds: 4)); // the next look at the device lists
      final s = devices.value;
      expect(s.notice, 'Jabra Evolve2 65 disconnected');
      expect(s.microphone, builtInMic);
      expect(s.speaker, builtInSpeaker);
      expect(audio.micOpen, builtInMic);
      expect(audio.speakerOpen, builtInSpeaker);

      devices.dismissNotice();
      async.elapse(const Duration(seconds: 4));
      expect(devices.value.notice, isNull, reason: 'nothing else changed');
      close(async, devices);
    });
  });

  test('a refused microphone or camera says so and can be tried again', () {
    fakeAsync((async) {
      final audio = FakeDeviceAudio(micros: () => async.elapsed.inMicroseconds)
        ..micError = const AudioUnavailable('IRNet isn\'t allowed to use the microphone', blocked: true);
      final camera = FakeDeviceCamera()..error = const CameraUnavailable('The camera is busy');
      final (:devices, audio: _, camera: _) = open(async, audio: audio, camera: camera);
      expect(devices.value.mic.status, DeviceStatus.blocked);
      expect(devices.value.mic.error, 'IRNet isn\'t allowed to use the microphone');
      expect(devices.value.cameraCheck.status, DeviceStatus.failed);
      expect(devices.value.speakerCheck.status, DeviceStatus.on, reason: 'the speaker needs no permission');

      audio.micError = null;
      camera.error = null;
      devices.retry(DeviceKind.microphone);
      devices.retry(DeviceKind.camera);
      async.flushMicrotasks();
      expect(devices.value.mic.status, DeviceStatus.on);
      expect(devices.value.cameraCheck.status, DeviceStatus.on);
      close(async, devices);
    });
  });

  test('the delay check finds its sweeps: speaker → air → microphone', () {
    fakeAsync((async) {
      final (:devices, :audio, camera: _) = open(async);
      devices.measureDelay();
      async.flushMicrotasks();
      expect(devices.value.running, SoundCheck.delay);
      async.elapse(const Duration(seconds: 6));

      final s = devices.value;
      expect(s.running, isNull);
      expect(audio.played, hasLength(CallDevicesBloc.delayProbes));
      final delay = s.delay!;
      expect(delay.heard, isTrue);
      expect(delay.delaysMs, hasLength(CallDevicesBloc.delayProbes));
      // 30 ms to the microphone, 10 ms for the microphone to deliver it.
      expect(delay.delayMs, closeTo(40, 0.5));
      expect(delay.grade, DelayGrade.good);
      expect(delay.speaker, 'MacBook Pro Speakers');
      expect(s.heard, isTrue, reason: 'the microphone heard the speaker');
      close(async, devices);
    });
  });

  test('with headphones the microphone hears nothing: no delay, no verdict on the speaker', () {
    fakeAsync((async) {
      final (:devices, :audio, camera: _) = open(async);
      audio.echo = null;
      devices.measureDelay();
      async.elapse(const Duration(seconds: 6));
      final s = devices.value;
      expect(s.delay!.heard, isFalse);
      expect(s.delay!.delayMs, isNull);
      expect(s.heard, isNull);
      close(async, devices);
    });
  });

  test('one sound check at a time; a speaker chosen meanwhile opens after it', () {
    fakeAsync((async) {
      final (:devices, :audio, camera: _) = open(async);
      devices.playTestSound();
      async.flushMicrotasks();
      expect(devices.value.running, SoundCheck.testSound);
      devices.measureDelay();
      devices.selectSpeaker(headsetSpeaker);
      async.elapse(const Duration(milliseconds: 500));
      expect(devices.value.running, SoundCheck.testSound);
      expect(audio.speakerOpen, builtInSpeaker, reason: 'the chime keeps playing where it started');

      async.elapse(const Duration(seconds: 2));
      expect(devices.value.running, isNull);
      expect(devices.value.askHeard, isTrue);
      expect(audio.played, hasLength(1), reason: 'the delay check was not queued');
      expect(audio.speakerOpen, headsetSpeaker);

      devices.answerHeard(true);
      expect(devices.value.heard, isTrue);
      expect(devices.value.askHeard, isFalse);
      close(async, devices);
    });
  });

  test('record and play back: five seconds from the microphone, then out of the speaker', () {
    fakeAsync((async) {
      final (:devices, :audio, camera: _) = open(async);
      devices.recordAndPlayBack();
      async.elapse(const Duration(seconds: 2));
      expect(devices.value.playback, PlaybackPhase.recording);
      expect(devices.value.progress, closeTo(0.4, 0.05));
      async.elapse(const Duration(milliseconds: 3200));
      expect(devices.value.playback, PlaybackPhase.playing);
      expect(audio.played.single.length, 5 * 48000);
      async.elapse(const Duration(seconds: 6));
      expect(devices.value.playback, PlaybackPhase.idle);
      expect(devices.value.running, isNull);
      close(async, devices);
    });
  });

  test('a hidden window lets go of the devices and takes them back when shown', () {
    fakeAsync((async) {
      final (:devices, :audio, :camera) = open(async);
      devices.measureDelay();
      async.elapse(const Duration(seconds: 1));
      devices.pause();
      async.flushMicrotasks();
      expect(audio.micOpen, isNull);
      expect(camera.openNow, 0);
      expect(devices.value.running, isNull);
      async.elapse(const Duration(seconds: 6));
      expect(devices.value.delay, isNull, reason: 'the interrupted check reports nothing');

      devices.resume();
      async.flushMicrotasks();
      expect(audio.micOpen, builtInMic);
      expect(camera.openNow, 1);
      expect(devices.value.mic.status, DeviceStatus.on);
      close(async, devices);
    });
  });

  test('a muted speaker is noticed, and so is turning it back on', () {
    fakeAsync((async) {
      final audio = FakeDeviceAudio(micros: () => async.elapsed.inMicroseconds)
        ..level = const OutputLevel(muted: true, volume: 0.5);
      final (:devices, audio: _, camera: _) = open(async, audio: audio);
      expect(devices.value.output!.silent, isTrue);

      audio.level = const OutputLevel(volume: 0.08);
      async.elapse(const Duration(seconds: 4));
      expect(devices.value.output!.silent, isFalse);
      expect(devices.value.output!.low, isTrue);

      // Read again as a sound check starts, not 4 s later.
      audio.level = const OutputLevel(volume: 0.7);
      devices.playTestSound();
      async.flushMicrotasks();
      expect(devices.value.output!.low, isFalse);
      async.elapse(const Duration(seconds: 2));

      devices.detach();
      async.flushMicrotasks();
      expect(devices.value.output, isNull);
      close(async, devices);
    });
  });

  test('turning the camera off closes it and is remembered', () {
    fakeAsync((async) {
      final (:devices, audio: _, :camera) = open(async);
      devices.setCameraOn(false);
      devices.setMirrored(false);
      async.flushMicrotasks();
      expect(camera.openNow, 0);
      expect(devices.value.cameraCheck.status, DeviceStatus.off);
      close(async, devices);

      final again = open(async);
      expect(again.devices.value.cameraOn, isFalse);
      expect(again.devices.value.mirrored, isFalse);
      expect(again.camera.opened, isEmpty);
      again.devices.setCameraOn(true);
      async.flushMicrotasks();
      expect(again.camera.openNow, 1);
      close(async, again.devices);
    });
  });

  group('speaker list', () {
    // ignore: invalid_use_of_internal_member
    PlaybackDevice listed(int id, String name, {bool isDefault = false}) => PlaybackDevice(id, isDefault, name);
    String show(MediaDevice d) => '${d.id} ${d.name}${d.isDefault ? ' (default)' : ''}';

    test('a monitor SoLoud leaves out (its name is too short) comes back with macOS\'s name', () {
      final devices = MiniaudioDeviceAudio.mergeOutputs(
        [null, listed(1, 'MacBook Pro Speakers'), listed(2, 'Microsoft Teams Audio')],
        [
          (name: 'VZ239', isDefault: true),
          (name: 'MacBook Pro Speakers', isDefault: false),
          (name: 'Microsoft Teams Audio', isDefault: false),
          (name: 'LG', isDefault: false), // left out at the end: not seen in SoLoud's list at all
        ],
      );
      expect(devices.map(show), [
        '0 VZ239 (default)',
        '1 MacBook Pro Speakers',
        '2 Microsoft Teams Audio',
        '3 LG',
      ]);
    });

    test('without a list that agrees, the devices SoLoud left out stay out', () {
      final slots = [null, listed(1, 'Speakers (Realtek Audio)', isDefault: true)];
      expect(MiniaudioDeviceAudio.mergeOutputs(slots, null).map(show), ['1 Speakers (Realtek Audio) (default)']);
      expect(
        MiniaudioDeviceAudio.mergeOutputs(slots, [(name: 'Other', isDefault: false), (name: 'Renamed', isDefault: true)])
            .map(show),
        ['1 Speakers (Realtek Audio) (default)'],
      );
    });
  });

  group('phone audio', () {
    const media = MethodChannel('ir_net/media');

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(media, null);
    });

    // miniaudio's Android backend only reports a microphone it can open,
    // which Android refuses before the permission is asked for (on opening
    // the microphone): the list came back empty, "No microphone found".
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      test('${platform.name} lists its audio route, with nothing opened and no permission asked', () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        debugDefaultTargetPlatformOverride = platform;
        final calls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(media, (call) async {
          calls.add(call.method);
          return call.method == 'audioRoute' ? {'input': 'Headset microphone', 'output': 'Phone speaker'} : null;
        });
        final audio = MiniaudioDeviceAudio();
        String show(MediaDevice d) => '${d.id} ${d.name}${d.isDefault ? ' (default)' : ''}';

        expect((await audio.microphones()).map(show), ['${MediaDevice.systemRoute} Headset microphone (default)']);
        expect((await audio.speakers()).map(show), ['${MediaDevice.systemRoute} Phone speaker (default)']);
        expect(calls, ['audioRoute', 'audioRoute']);
      });
    }
  });
}
