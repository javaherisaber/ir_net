import 'dart:async';
import 'dart:io' show Directory, File;

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:ir_net/data/call_devices.dart';

import 'media_access.dart';

/// The camera can't be used; [blocked] when the system's privacy settings
/// refused it.
class CameraUnavailable implements Exception {
  const CameraUnavailable(this.message, {this.blocked = false});
  final String message;
  final bool blocked;

  @override
  String toString() => message;
}

/// An open camera with a live preview.
abstract class CameraSession {
  MediaDevice get camera;

  /// From asking for the camera to its first frame.
  Duration get startup;

  /// Width ÷ height of the frames as the camera delivers them (landscape for
  /// a phone's sensor; [preview] is then shown turned upright).
  double get aspectRatio;

  /// Front-facing: shown mirrored, like the self-view of a call.
  bool get frontFacing;

  /// Resolution, frame rate and delay, as they are measured.
  ValueListenable<CameraStats> get stats;

  Widget preview();
  Future<void> close();
}

/// Lists and opens cameras for the device check.
abstract class DeviceCamera {
  /// Why no camera can be listed here, or null.
  String? get unsupportedReason;

  /// Whether [open] can show a preview here (Linux only lists cameras).
  bool get canPreview;

  Future<List<MediaDevice>> cameras();

  /// Throws [CameraUnavailable].
  Future<CameraSession> open(MediaDevice camera);
}

/// The platform camera for this build: IRNet's own on macOS, the camera
/// plugins on Android, iOS, Windows and the web, and a list-only one on Linux.
DeviceCamera platformCamera() {
  if (kIsWeb) return PluginDeviceCamera();
  return switch (defaultTargetPlatform) {
    TargetPlatform.macOS => MacDeviceCamera(),
    TargetPlatform.linux => LinuxDeviceCamera(),
    _ => PluginDeviceCamera(),
  };
}

// ───────────────────────────── camera plugins ─────────────────────────────

/// Android (CameraX), iOS (AVFoundation), Windows (Media Foundation) and the
/// web, through the camera plugin's platform interface.
class PluginDeviceCamera implements DeviceCamera {
  PluginDeviceCamera({MediaAccess access = const MediaAccess()}) : _access = access;

  final MediaAccess _access;
  final _descriptions = <String, CameraDescription>{};

  CameraPlatform get _platform => CameraPlatform.instance;

  @override
  String? get unsupportedReason => null;

  @override
  bool get canPreview => true;

  @override
  Future<List<MediaDevice>> cameras() async {
    final List<CameraDescription> list;
    try {
      list = await _platform.availableCameras();
    } on CameraException catch (e) {
      if (_isBlocked(e.code)) return const [];
      rethrow;
    }
    _descriptions
      ..clear()
      ..addEntries(list.map((d) => MapEntry(d.name, d)));
    final seen = <String, int>{};
    final devices = <MediaDevice>[];
    for (final d in list) {
      final base = _label(d, devices.length);
      final count = seen[base] = (seen[base] ?? 0) + 1;
      devices.add(MediaDevice(
        kind: DeviceKind.camera,
        id: d.name,
        name: count == 1 ? base : '$base $count',
        isDefault: devices.isEmpty,
        detail: switch (d.lensDirection) {
          CameraLensDirection.front => 'Front',
          CameraLensDirection.back => 'Back',
          CameraLensDirection.external => 'External',
        },
      ));
    }
    return devices;
  }

  /// Phones name cameras by number or by a long system id; Windows adds the
  /// device path in angle brackets.
  static String _label(CameraDescription d, int index) {
    if (kIsWeb) return d.name.isEmpty ? 'Camera ${index + 1}' : d.name;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      final bracket = d.name.indexOf(' <');
      return bracket > 0 ? d.name.substring(0, bracket) : d.name;
    }
    final lens = switch (d.lensType) {
      CameraLensType.ultraWide => ' (ultra wide)',
      CameraLensType.telephoto => ' (telephoto)',
      _ => '',
    };
    return switch (d.lensDirection) {
      CameraLensDirection.front => 'Front camera$lens',
      CameraLensDirection.back => 'Back camera$lens',
      CameraLensDirection.external => 'External camera',
    };
  }

  /// Refusals, by the codes the Android, iOS and web plugins use.
  static bool _isBlocked(String code) => const {
        'CameraAccessDenied',
        'CameraAccessDeniedWithoutPrompt',
        'CameraAccessRestricted',
        'cameraPermission',
        'permissionDenied',
      }.contains(code);

  @override
  Future<CameraSession> open(MediaDevice camera) async {
    var description = _descriptions[camera.id];
    if (description == null) {
      await cameras();
      description = _descriptions[camera.id];
    }
    if (description == null) throw CameraUnavailable('${camera.name} is no longer connected');
    // iOS asks through the plugin; this only reports an earlier refusal.
    final permission = await _access.permission(DeviceKind.camera);
    if (permission == MediaPermission.denied || permission == MediaPermission.restricted) {
      throw const CameraUnavailable('IRNet isn\'t allowed to use the camera', blocked: true);
    }
    final watch = Stopwatch()..start();
    int? id;
    try {
      id = await _platform.createCameraWithSettings(
        description,
        const MediaSettings(resolutionPreset: ResolutionPreset.high, fps: 30, enableAudio: false),
      );
      final initialized = _platform.onCameraInitialized(id).first;
      await _platform.initializeCamera(id);
      final event = await initialized.timeout(const Duration(seconds: 12));
      final session = _PluginCameraSession(
        _platform,
        id,
        camera,
        watch.elapsed,
        event.previewWidth,
        event.previewHeight,
        frontFacing: description.lensDirection != CameraLensDirection.back,
      );
      unawaited(session.measureFrameRate());
      return session;
    } on CameraException catch (e) {
      if (id != null) unawaited(_platform.dispose(id).catchError((_) {}));
      throw CameraUnavailable(_message(e), blocked: _refused(e));
    } on TimeoutException {
      if (id != null) unawaited(_platform.dispose(id).catchError((_) {}));
      throw CameraUnavailable('${camera.name} didn\'t start (it may be in use by another app)');
    }
  }

  /// A refusal: by code on Android, iOS and the web; Windows only says
  /// "Access is denied" (Settings > Privacy > Camera).
  static bool _refused(CameraException e) =>
      _isBlocked(e.code) || (e.description ?? '').toLowerCase().contains('access is denied');

  static String _message(CameraException e) {
    if (_refused(e)) return 'IRNet isn\'t allowed to use the camera';
    final text = e.description ?? e.code;
    return text.isEmpty ? 'The camera didn\'t open' : 'The camera didn\'t open: $text';
  }
}

class _PluginCameraSession implements CameraSession {
  _PluginCameraSession(
    this._platform,
    this._id,
    this.camera,
    this.startup,
    double width,
    double height, {
    required this.frontFacing,
  })  : aspectRatio = height == 0 ? 16 / 9 : width / height,
        _stats = ValueNotifier(CameraStats(width: width.round(), height: height.round()));

  final CameraPlatform _platform;
  final int _id;
  final ValueNotifier<CameraStats> _stats;
  bool _closed = false;

  @override
  final MediaDevice camera;

  @override
  final Duration startup;

  @override
  final double aspectRatio;

  @override
  final bool frontFacing;

  @override
  ValueListenable<CameraStats> get stats => _stats;

  @override
  Widget preview() => _platform.buildPreview(_id);

  /// Counts the frames of a short image stream where the platform has one
  /// (Android and iOS). Streaming costs CPU, so it stops after two seconds.
  Future<void> measureFrameRate() async {
    if (!_platform.supportsImageStreaming()) return;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (_closed) return;
    final times = <int>[];
    final watch = Stopwatch()..start();
    StreamSubscription<CameraImageData>? sub;
    try {
      sub = _platform.onStreamedFrameAvailable(_id).listen((_) => times.add(watch.elapsedMicroseconds));
      await Future<void>.delayed(const Duration(milliseconds: 2200));
    } catch (e) {
      debugPrint('Camera frame rate unavailable: $e');
    } finally {
      await sub?.cancel();
    }
    // Skip the first frames: the stream takes a moment to settle.
    final settled = times.where((t) => t > 400000).toList();
    if (_closed || settled.length < 3) return;
    final fps = (settled.length - 1) * 1e6 / (settled.last - settled.first);
    _stats.value = _stats.value.merge(CameraStats(fps: fps));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _platform.dispose(_id);
    } catch (e) {
      debugPrint('Closing the camera failed: $e');
    }
  }
}

// ───────────────────────────── macOS ─────────────────────────────

/// macOS: AVFoundation capture in the app (MediaAccess.swift), drawn
/// through a Flutter texture. Each frame's capture timestamp gives the delay
/// from the sensor to IRNet.
class MacDeviceCamera implements DeviceCamera {
  MacDeviceCamera({MediaAccess access = const MediaAccess()}) : _access = access;

  final MediaAccess _access;
  Stream<Map<Object?, Object?>>? _events;

  @override
  String? get unsupportedReason => null;

  @override
  bool get canPreview => true;

  @override
  Future<List<MediaDevice>> cameras() async {
    final list = await MediaAccess.channel.invokeListMethod<Map<Object?, Object?>>('cameras') ?? const [];
    return [
      for (final c in list)
        MediaDevice(
          kind: DeviceKind.camera,
          id: c['id']! as String,
          name: c['name']! as String,
          isDefault: c['isDefault'] == true,
          detail: switch (c['type']) {
            'continuity' => 'iPhone (Continuity Camera)',
            'deskView' => 'Desk View',
            'external' => 'External',
            _ => 'Built-in',
          },
        ),
    ];
  }

  @override
  Future<CameraSession> open(MediaDevice camera) async {
    final permission = await _access.permission(DeviceKind.camera, request: true);
    if (permission == MediaPermission.denied || permission == MediaPermission.restricted) {
      throw const CameraUnavailable('IRNet isn\'t allowed to use the camera', blocked: true);
    }
    final events = _events ??= MediaAccess.cameraStats.receiveBroadcastStream().cast<Map<Object?, Object?>>();
    final Map<Object?, Object?> opened;
    try {
      opened = await MediaAccess.channel.invokeMapMethod<Object?, Object?>('openCamera', {'id': camera.id}) ?? const {};
    } on PlatformException catch (e) {
      throw CameraUnavailable(e.message ?? 'The camera didn\'t open', blocked: e.code == 'blocked');
    }
    final texture = opened['textureId']! as int;
    final width = (opened['width'] as num?)?.toDouble() ?? 1280;
    final height = (opened['height'] as num?)?.toDouble() ?? 720;
    return _MacCameraSession(
      texture,
      camera,
      Duration(milliseconds: (opened['startupMs'] as num?)?.round() ?? 0),
      width,
      height,
      events,
    );
  }
}

class _MacCameraSession implements CameraSession {
  _MacCameraSession(this._texture, this.camera, this.startup, double width, double height,
      Stream<Map<Object?, Object?>> events)
      : aspectRatio = height == 0 ? 16 / 9 : width / height,
        _stats = ValueNotifier(CameraStats(width: width.round(), height: height.round())) {
    _sub = events.where((e) => e['textureId'] == _texture).listen((e) {
      _stats.value = _stats.value.merge(CameraStats(
        width: (e['width'] as num?)?.round(),
        height: (e['height'] as num?)?.round(),
        fps: (e['fps'] as num?)?.toDouble(),
        delayMs: (e['delayMs'] as num?)?.toDouble(),
      ));
    });
  }

  final int _texture;
  final ValueNotifier<CameraStats> _stats;
  late final StreamSubscription<Map<Object?, Object?>> _sub;
  bool _closed = false;

  @override
  final MediaDevice camera;

  @override
  final Duration startup;

  @override
  final double aspectRatio;

  @override
  bool get frontFacing => true;

  @override
  ValueListenable<CameraStats> get stats => _stats;

  @override
  Widget preview() => Texture(textureId: _texture);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    try {
      await MediaAccess.channel.invokeMethod<void>('closeCamera', {'textureId': _texture});
    } catch (e) {
      debugPrint('Closing the camera failed: $e');
    }
  }
}

// ───────────────────────────── Linux ─────────────────────────────

/// Linux: cameras are listed from Video4Linux, without a preview.
class LinuxDeviceCamera implements DeviceCamera {
  LinuxDeviceCamera({this.root = '/sys/class/video4linux'});

  final String root;

  @override
  String? get unsupportedReason => null;

  @override
  bool get canPreview => false;

  @override
  Future<List<MediaDevice>> cameras() async {
    final dir = Directory(root);
    if (!await dir.exists()) return const [];
    final nodes = await dir.list().where((e) => e.path.split('/').last.startsWith('video')).toList();
    nodes.sort((a, b) => _number(a.path).compareTo(_number(b.path)));
    final devices = <MediaDevice>[];
    for (final node in nodes) {
      // Each camera also has metadata nodes; its picture comes from index 0.
      final index = await _read('${node.path}/index');
      if (index != null && index != '0') continue;
      final name = await _read('${node.path}/name');
      final dev = '/dev/${node.path.split('/').last}';
      devices.add(MediaDevice(
        kind: DeviceKind.camera,
        id: dev,
        name: name == null || name.isEmpty ? dev : name,
        isDefault: devices.isEmpty,
        detail: dev,
      ));
    }
    return devices;
  }

  static int _number(String path) => int.tryParse(path.split('/').last.replaceFirst('video', '')) ?? 0;

  static Future<String?> _read(String path) async {
    try {
      return (await File(path).readAsString()).trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<CameraSession> open(MediaDevice camera) =>
      Future.error(const CameraUnavailable('Camera previews aren\'t available on Linux yet'));
}
