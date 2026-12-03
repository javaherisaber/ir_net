import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter_recorder/flutter_recorder.dart';
import 'package:flutter_soloud/flutter_soloud.dart';

// The device lists are read on a background isolate. On macOS Flutter runs
// the app's Dart code on the main thread, the one that draws the window, and
// miniaudio's enumeration is a synchronous call into CoreAudio (WASAPI, ALSA,
// PulseAudio elsewhere) that can take a while, the first time especially.
// Device lists are only read between opening and closing devices
// (CallDevicesBloc runs those one after another), so the plugins' native
// state isn't touched from two threads at once.

/// The microphones flutter_recorder can open, by their ids.
Future<List<CaptureDevice>> listCaptureDevices() => Isolate.run(() => Recorder.instance.listCaptureDevices());

/// [playbackDevices], read on a background isolate.
Future<List<PlaybackDevice?>> listPlaybackDevices() => Isolate.run(playbackDevices);

typedef _ListNative = Void Function(Pointer<Pointer<Char>>, Pointer<Pointer<Int>>, Pointer<Pointer<Int>>, Pointer<Int>);
typedef _List = void Function(Pointer<Pointer<Char>>, Pointer<Pointer<Int>>, Pointer<Pointer<Int>>, Pointer<Int>);
typedef _FreeNative = Void Function(Pointer<Pointer<Char>>, Pointer<Pointer<Int>>, Pointer<Pointer<Int>>, Int);
typedef _Free = void Function(Pointer<Pointer<Char>>, Pointer<Pointer<Int>>, Pointer<Pointer<Int>>, int);

/// The speakers miniaudio lists, by the id SoLoud opens them with (their
/// index), with null for the ones SoLoud leaves out.
///
/// SoLoud's own [SoLoud.listPlaybackDevices] (3.5.4) throws on any system
/// with an output named in 5 characters or fewer, such as a monitor's
/// "VZ239" speakers: its native side skips that device but leaves its slot
/// empty while counting only the others, and its Dart side then reads the
/// empty slot. This calls the same native function and keeps the gaps, so
/// the ids stay right (a gap at the end can't be seen).
List<PlaybackDevice?> playbackDevices() {
  final lib = _library();
  final list = lib.lookupFunction<_ListNative, _List>('listPlaybackDevices');
  final free = lib.lookupFunction<_FreeNative, _Free>('freeListPlaybackDevices');
  // A slot per device miniaudio lists, wherever the gaps fall (SoLoud
  // itself allows 50).
  const slots = 256;
  final names = calloc<Pointer<Char>>(slots);
  final ids = calloc<Pointer<Int>>(slots);
  final defaults = calloc<Pointer<Int>>(slots);
  final count = calloc<Int>();
  try {
    list(names, ids, defaults, count);
    final devices = <PlaybackDevice?>[];
    for (var i = 0; i < slots; i++) {
      final name = names[i];
      final id = ids[i];
      if (name == nullptr || id == nullptr) {
        devices.add(null);
        continue;
      }
      final utf8Name = name.cast<Utf8>();
      final text = utf8.decode(utf8Name.cast<Uint8>().asTypedList(utf8Name.length), allowMalformed: true);
      final isDefault = defaults[i] != nullptr && defaults[i].value == 1;
      // SoLoud builds these only from its own list; this is that list.
      // ignore: invalid_use_of_internal_member
      devices.add(PlaybackDevice(id.value, isDefault, text));
    }
    while (devices.isNotEmpty && devices.last == null) {
      devices.removeLast();
    }
    return devices;
  } finally {
    // Frees what the native side allocated (empty slots are null).
    free(names, ids, defaults, slots);
    calloc
      ..free(names)
      ..free(ids)
      ..free(defaults)
      ..free(count);
  }
}

/// Where flutter_soloud's native code lives, as the plugin itself opens it.
DynamicLibrary _library() {
  if (Platform.isLinux || Platform.isAndroid) return DynamicLibrary.open('libflutter_soloud_plugin.so');
  if (Platform.isWindows) return DynamicLibrary.open('flutter_soloud_plugin.dll');
  return DynamicLibrary.process();
}
