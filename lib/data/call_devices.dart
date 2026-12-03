import 'dart:math' as math;

/// The three devices a call uses.
enum DeviceKind { microphone, speaker, camera }

extension DeviceKindLabel on DeviceKind {
  String get label => switch (this) {
        DeviceKind.microphone => 'Microphone',
        DeviceKind.speaker => 'Speaker',
        DeviceKind.camera => 'Camera',
      };
}

/// A microphone, speaker or camera the system lists.
class MediaDevice {
  const MediaDevice({
    required this.kind,
    required this.id,
    required this.name,
    this.isDefault = false,
    this.detail,
  });

  /// The [id] of a phone's microphone or speaker: whatever the system routes
  /// audio to (built-in, headset, Bluetooth).
  static const systemRoute = 'route';

  final DeviceKind kind;

  /// What the backend opens it by. Audio backends number their devices, so
  /// the id of a device can change when another one is plugged in: a saved
  /// choice is matched by [name] first.
  final String id;
  final String name;

  /// The system's default device of its kind.
  final bool isDefault;

  /// A second line: "Front", "External", "System default"…
  final String? detail;

  @override
  bool operator ==(Object other) =>
      other is MediaDevice && other.kind == kind && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(kind, id, name);

  @override
  String toString() => 'MediaDevice($kind, $id, $name${isDefault ? ', default' : ''})';
}

/// [list]'s device named like [savedName] (or with [savedId]), else its
/// default, else its first. Null for an empty list.
MediaDevice? pickDevice(List<MediaDevice> list, {String? savedName, String? savedId}) {
  if (list.isEmpty) return null;
  if (savedName != null) {
    final byName = list.where((d) => d.name == savedName).toList();
    if (byName.length == 1) return byName.single;
    for (final d in byName) {
      if (d.id == savedId) return d;
    }
    if (byName.isNotEmpty) return byName.first;
  }
  if (savedId != null) {
    for (final d in list) {
      if (d.id == savedId) return d;
    }
  }
  for (final d in list) {
    if (d.isDefault) return d;
  }
  return list.first;
}

/// A system permission for the microphone or camera.
enum MediaPermission { granted, denied, restricted, notDetermined }

/// Where a device check stands.
enum DeviceStatus {
  /// Not running (turned off, or the section isn't open).
  off,
  starting,
  on,

  /// The system refused access (privacy settings).
  blocked,

  /// No device of this kind, or this platform can't open it.
  unavailable,

  /// It was found but failed to open (busy, unplugged, driver error).
  failed,
}

/// A speaker's volume as the system has it, where it can be read (macOS and
/// Android).
class OutputLevel {
  const OutputLevel({this.muted = false, this.volume});

  final bool muted;

  /// 0–1, or null when the device has no volume of its own (many monitors).
  final double? volume;

  /// Nothing will come out of it.
  bool get silent => muted || (volume != null && volume! < 0.01);

  /// Low enough to miss the test sound.
  bool get low => !silent && volume != null && volume! < 0.15;

  @override
  bool operator ==(Object other) => other is OutputLevel && other.muted == muted && other.volume == volume;

  @override
  int get hashCode => Object.hash(muted, volume);
}

/// What the microphone is picking up, from its latest few seconds.
class MicReading {
  const MicReading({
    required this.levelDb,
    required this.peakDb,
    this.noiseDb,
    this.hearing = false,
    this.silent = false,
    this.clipping = false,
  });

  static const quiet = MicReading(levelDb: -120, peakDb: -120);

  /// Loudness of the latest chunk (RMS, dBFS).
  final double levelDb;

  /// Loudest peak of the last few seconds (dBFS).
  final double peakDb;

  /// Background noise: the quiet floor between sounds (dBFS).
  final double? noiseDb;

  /// A voice or other sound well above the background just now.
  final bool hearing;

  /// Only digital zeros for over a second: a muted or blocked microphone,
  /// not a quiet room (real microphones always pick up some noise).
  final bool silent;

  /// Peaks hit full scale: the input gain is too high, the voice distorts.
  final bool clipping;

  /// 0–1 for a level meter: −60 dBFS (silence) to 0 dBFS.
  double get meter => ((levelDb + 60) / 60).clamp(0.0, 1.0);
}

/// Outcome of the speaker → microphone delay check: short sweeps played on
/// the speaker and found again in what the microphone recorded.
class AudioDelayResult {
  const AudioDelayResult({
    required this.at,
    required this.probes,
    required this.delaysMs,
    this.score = 0,
    this.speaker,
    this.microphone,
  });

  final DateTime at;

  /// Sweeps played.
  final int probes;

  /// Speaker-to-microphone delay of each sweep the microphone heard.
  final List<double> delaysMs;

  /// How clearly the sweeps were heard (normalised correlation, 0–1).
  final double score;
  final String? speaker;
  final String? microphone;

  /// Most of the sweeps came back: the speaker plays and the microphone hears.
  bool get heard => delaysMs.isNotEmpty && delaysMs.length * 2 >= probes;

  /// The typical round trip (median), null when not [heard].
  double? get delayMs {
    if (!heard) return null;
    final sorted = [...delaysMs]..sort();
    final mid = sorted.length ~/ 2;
    return sorted.length.isOdd ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
  }

  /// How much the sweeps disagreed (max − min).
  double? get spreadMs => delaysMs.length < 2 ? null : delaysMs.reduce(math.max) - delaysMs.reduce(math.min);

  DelayGrade? get grade => delayMs == null ? null : DelayGrade.of(delayMs!);
}

/// How much a device round trip eats into a call's delay budget. A call
/// feels natural up to ~150 ms one way (ITU-T G.114); each side's devices
/// take about half of their round trip from it.
enum DelayGrade {
  good('Good', 150),
  fair('Noticeable', 300),
  poor('Slow', double.infinity);

  const DelayGrade(this.label, this.underMs);
  final String label;
  final double underMs;

  static DelayGrade of(double ms) => DelayGrade.values.firstWhere((g) => ms < g.underMs);
}

/// What a camera is delivering.
class CameraStats {
  const CameraStats({this.width, this.height, this.fps, this.delayMs});

  final int? width;
  final int? height;

  /// Frames per second measured from the frames that arrived.
  final double? fps;

  /// From the sensor's capture to the frame reaching IRNet (macOS only).
  final double? delayMs;

  CameraStats merge(CameraStats other) => CameraStats(
        width: other.width ?? width,
        height: other.height ?? height,
        fps: other.fps ?? fps,
        delayMs: other.delayMs ?? delayMs,
      );
}
