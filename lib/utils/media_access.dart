import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:url_launcher/url_launcher.dart';

/// The app's own native side of the device checks (`ir_net/media`):
/// microphone and camera permissions everywhere a system asks for them,
/// the iOS audio session, the phones' audio route names, and the macOS
/// camera (see MediaAccess.swift).
class MediaAccess {
  const MediaAccess();

  static const channel = MethodChannel('ir_net/media');

  /// Per-second frame rate and delay of open macOS cameras.
  static const cameraStats = EventChannel('ir_net/media/camera_stats');

  /// The system's answer for [kind]; asks the user first when it hasn't been
  /// asked yet and [request] is set. Granted where the system doesn't ask
  /// (Windows and Linux leave it to their privacy settings).
  Future<MediaPermission> permission(DeviceKind kind, {bool request = false}) async {
    if (kIsWeb) return MediaPermission.granted;
    try {
      final answer = await channel.invokeMethod<String>('permission', {'kind': kind.name, 'request': request});
      return MediaPermission.values.firstWhere((p) => p.name == answer, orElse: () => MediaPermission.granted);
    } on MissingPluginException {
      return MediaPermission.granted;
    } on PlatformException {
      return MediaPermission.granted;
    }
  }

  /// Opens the system's privacy settings for [kind] (its sound settings for
  /// the speaker); false where there is no such page.
  Future<bool> openSettings(DeviceKind kind) async {
    if (kIsWeb) return false;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      final page = switch (kind) {
        DeviceKind.microphone => 'privacy-microphone',
        DeviceKind.camera => 'privacy-webcam',
        DeviceKind.speaker => 'sound',
      };
      return launchUrl(Uri.parse('ms-settings:$page'));
    }
    try {
      return await channel.invokeMethod<bool>('openSettings', {'kind': kind.name}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// iOS: records and plays at once, out of the loudspeaker rather than the
  /// earpiece, without voice processing (it would cancel the delay check's
  /// sweeps). Nothing elsewhere.
  Future<void> prepareAudio() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await channel.invokeMethod<void>('prepareAudio');
    } on MissingPluginException {
      // Older native side: the audio engine's own session setup applies.
    } on PlatformException catch (e) {
      // Another app holds the audio session; opening the device will tell.
      debugPrint('Preparing the audio session failed: ${e.message}');
    }
  }

  /// iOS: lets other apps' audio go back to normal.
  Future<void> releaseAudio() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      await channel.invokeMethod<void>('releaseAudio');
    } on MissingPluginException {
      // Nothing to release.
    } on PlatformException {
      // Nothing to release.
    }
  }

  /// macOS: every speaker in the order miniaudio numbers them, with the
  /// names SoLoud drops (see playbackDevices). Null elsewhere.
  Future<List<({String name, bool isDefault})>?> outputs() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return null;
    try {
      final list = await channel.invokeListMethod<Map<Object?, Object?>>('outputs');
      return [for (final m in list ?? const <Map<Object?, Object?>>[]) (name: '${m['name']}', isDefault: m['isDefault'] == true)];
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// The volume and mute of the speaker named [name] (the default one when
  /// null) on macOS, or of media playback on Android; null elsewhere.
  Future<OutputLevel?> outputLevel(String? name) async {
    if (kIsWeb || (defaultTargetPlatform != TargetPlatform.macOS && defaultTargetPlatform != TargetPlatform.android)) {
      return null;
    }
    try {
      final level = await channel.invokeMapMethod<String, Object?>('outputLevel', {'name': name});
      if (level == null || level.isEmpty) return null;
      return OutputLevel(muted: level['muted'] == true, volume: (level['volume'] as num?)?.toDouble());
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Phones: what the system routes audio to right now ("Speaker",
  /// "AirPods Pro"…), since they offer one default device per direction.
  Future<({String? input, String? output})> audioRoute() async {
    if (kIsWeb || (defaultTargetPlatform != TargetPlatform.iOS && defaultTargetPlatform != TargetPlatform.android)) {
      return (input: null, output: null);
    }
    try {
      final route = await channel.invokeMapMethod<String, String>('audioRoute');
      return (input: route?['input'], output: route?['output']);
    } on MissingPluginException {
      return (input: null, output: null);
    } on PlatformException {
      return (input: null, output: null);
    }
  }
}
