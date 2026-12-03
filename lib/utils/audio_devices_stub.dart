import 'package:flutter_recorder/flutter_recorder.dart';
import 'package:flutter_soloud/flutter_soloud.dart';

// The web has no device checks; the plugins' own lists, should they be asked.

Future<List<CaptureDevice>> listCaptureDevices() async => Recorder.instance.listCaptureDevices();

Future<List<PlaybackDevice?>> listPlaybackDevices() async => SoLoud.instance.listPlaybackDevices();
