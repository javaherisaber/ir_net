import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../vpn_engine.dart' show DesktopVpnEngine;
import '../xray_runner.dart';
import 'share_pairing.dart';

/// What the share core runs with: the core for while IRNet's VPN is on and
/// while it's off (see ShareConfig.cores), and what the notification and
/// discovery say.
class ShareRunSpec {
  const ShareRunSpec({
    required this.configOn,
    required this.configOff,
    required this.vpnOn,
    required this.hostId,
    required this.hostName,
    required this.port,
    required this.title,
    required this.textOn,
    required this.textOff,
    this.stopLabel = 'Stop sharing',
  });

  final String configOn;
  final String configOff;
  final bool vpnOn;
  final String hostId;
  final String hostName;
  final int port;
  final String title;
  final String textOn;
  final String textOff;
  final String stopLabel;

  Map<String, dynamic> toJson() => {
        'configOn': configOn,
        'configOff': configOff,
        'vpnOn': vpnOn,
        'hostId': hostId,
        'hostName': hostName,
        'port': port,
        'title': title,
        'textOn': textOn,
        'textOff': textOff,
        'stopLabel': stopLabel,
      };
}

@immutable
class ShareHostStatus {
  const ShareHostStatus({this.running = false, this.vpnOn = false, this.error, this.stoppedByUser = false});

  final bool running;

  /// Which core runs: the one into IRNet's VPN, or the one for while it's off.
  final bool vpnOn;

  /// Why the share core isn't running (a port in use, say).
  final String? error;

  /// Android: sharing was stopped from its notification.
  final bool stoppedByUser;

  static ShareHostStatus fromMap(Map<Object?, Object?> m) => ShareHostStatus(
        running: m['running'] == true,
        vpnOn: m['vpnOn'] == true,
        error: m['error'] is String && (m['error'] as String).isNotEmpty ? m['error'] as String : null,
        stoppedByUser: m['stoppedByUser'] == true,
      );

  @override
  bool operator ==(Object other) =>
      other is ShareHostStatus &&
      other.running == running &&
      other.vpnOn == vpnOn &&
      other.error == error &&
      other.stoppedByUser == stoppedByUser;

  @override
  int get hashCode => Object.hash(running, vpnOn, error, stoppedByUser);
}

/// Runs the share core where this platform can: a foreground service of its
/// own on Android (VpnShareService.kt), which carries on with the app closed;
/// a child Xray process on desktop, which runs while IRNet does (in the menu
/// bar or tray, window closed or not).
abstract class ShareHost {
  static ShareHost? forPlatform() {
    if (kIsWeb) return null;
    if (Platform.isAndroid) return AndroidShareHost();
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      final binary = XrayBinary.locate();
      return binary == null ? null : DesktopShareHost(ProcessXrayRunner(binary));
    }
    return null; // iOS: no VPN of its own to share
  }

  /// Starts sharing, or updates it in place. Throws [ShareHostException].
  Future<void> run(ShareRunSpec spec);

  Future<void> stop();

  /// Lets discovery answer devices looking for any share until [until]
  /// (while a pairing code is on screen); null stops that.
  Future<void> setPairing(DateTime? until);

  Future<ShareHostStatus> status();

  Stream<ShareHostStatus> get statusChanges;

  /// Forgets "stopped from the notification" once the app has acted on it.
  Future<void> clearStoppedByUser() async {}

  /// This device's name as other devices should see it.
  Future<String> deviceName();

  /// Android: opens the hotspot settings (apps can't turn it on).
  bool get canOpenHotspotSettings => false;
  Future<bool> openHotspotSettings() async => false;

  /// Whether the host follows IRNet's VPN by itself (Android's share
  /// service listens to the VPN service); otherwise the app calls [run]
  /// again whenever the VPN comes up or goes down.
  bool get followsVpn => false;
}

class ShareHostException implements Exception {
  const ShareHostException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AndroidShareHost extends ShareHost {
  static const _channel = MethodChannel('ir_net/lan_share');
  static const _statusChannel = EventChannel('ir_net/lan_share_status');

  Stream<ShareHostStatus>? _changes;

  @override
  bool get followsVpn => true;

  @override
  Future<void> run(ShareRunSpec spec) async {
    try {
      await _channel.invokeMethod('start', {'spec': jsonEncode(spec.toJson())});
    } on PlatformException catch (e) {
      throw ShareHostException('Android didn\'t let sharing start: ${e.message ?? e.code}');
    }
  }

  @override
  Future<void> stop() => _channel.invokeMethod('stop');

  @override
  Future<void> setPairing(DateTime? until) =>
      _channel.invokeMethod('pairing', {'until': until?.millisecondsSinceEpoch ?? 0});

  @override
  Future<ShareHostStatus> status() async {
    try {
      final m = await _channel.invokeMapMethod<Object?, Object?>('status');
      return m == null ? const ShareHostStatus() : ShareHostStatus.fromMap(m);
    } catch (_) {
      return const ShareHostStatus();
    }
  }

  @override
  Stream<ShareHostStatus> get statusChanges => _changes ??= _statusChannel
      .receiveBroadcastStream()
      .where((e) => e is Map)
      .map((e) => ShareHostStatus.fromMap(e as Map))
      .handleError((Object e) => debugPrint('Share status stream failed: $e'))
      .asBroadcastStream();

  @override
  Future<void> clearStoppedByUser() => _channel.invokeMethod('clearStoppedByUser');

  @override
  Future<String> deviceName() async {
    try {
      final name = await _channel.invokeMethod<String>('deviceName');
      if (name != null && name.trim().isNotEmpty) return name.trim();
    } catch (_) {}
    return 'Android phone';
  }

  @override
  bool get canOpenHotspotSettings => true;

  @override
  Future<bool> openHotspotSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openHotspotSettings') ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// Desktop: the share core is an ordinary (unprivileged) Xray process; the
/// VPN core's admin helpers aren't involved. Discovery answers from here.
class DesktopShareHost extends ShareHost {
  DesktopShareHost(this._runner);

  final XrayRunner _runner;
  XrayInstance? _instance;
  String? _runningConfig;
  ShareResponder? _responder;
  ShareHostStatus _status = const ShareHostStatus();
  final _changes = StreamController<ShareHostStatus>.broadcast();
  Future<void> _queue = Future.value();

  Future<void> _serial(Future<void> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  void _set(ShareHostStatus s) {
    if (s == _status) return;
    _status = s;
    _changes.add(s);
  }

  /// The share core's pid, so one a crash left behind is stopped next time.
  static Future<File> _pidFile() async => File('${(await ProcessXrayRunner.workDir()).path}/share-core.pid');
  bool _orphanChecked = false;

  Future<void> _stopOrphan() async {
    if (_orphanChecked) return;
    _orphanChecked = true;
    try {
      final file = await _pidFile();
      if (!await file.exists()) return;
      final pid = int.tryParse((await file.readAsString()).trim());
      await file.delete();
      if (pid != null && await DesktopVpnEngine.isOurCore(pid)) Process.killPid(pid);
    } catch (e) {
      debugPrint('Share: orphan check failed: $e');
    }
  }

  Future<void> _savePid(int? pid) async {
    try {
      final file = await _pidFile();
      if (pid == null) {
        if (await file.exists()) await file.delete();
      } else {
        await file.writeAsString('$pid');
      }
    } catch (_) {}
  }

  @override
  Future<void> run(ShareRunSpec spec) => _serial(() async {
        await _stopOrphan();
        final want = spec.vpnOn ? spec.configOn : spec.configOff;
        final responder = _responder;
        if (responder == null || responder.hostId != spec.hostId) {
          responder?.stop();
          final r = _responder = ShareResponder(hostId: spec.hostId, name: spec.hostName, port: spec.port);
          try {
            await r.start();
          } catch (e) {
            // Another app has the port: paired devices still find this one
            // by its last address or as their router.
            debugPrint('Share discovery unavailable: $e');
          }
        } else {
          responder
            ..name = spec.hostName
            ..port = spec.port;
        }
        final current = _instance;
        if (current != null && !current.hasExited && want == _runningConfig) {
          _set(ShareHostStatus(running: true, vpnOn: spec.vpnOn));
          return;
        }
        _instance = null;
        _runningConfig = null;
        await current?.stop();
        final XrayInstance instance;
        try {
          instance = await _runner.start(want, label: 'share');
        } on XrayStartException catch (e) {
          _set(ShareHostStatus(error: e.message));
          throw ShareHostException(e.message);
        }
        // Xray exits at once on a bad config or a port in use.
        await Future.any([instance.exited, Future<void>.delayed(const Duration(milliseconds: 700))]);
        if (instance.hasExited) {
          final tail = instance.logTail;
          final message = tail.isEmpty ? 'The share core stopped right after starting' : tail;
          _set(ShareHostStatus(error: message));
          throw ShareHostException(message);
        }
        _instance = instance;
        _runningConfig = want;
        await _savePid(instance.pid);
        _set(ShareHostStatus(running: true, vpnOn: spec.vpnOn));
        unawaited(instance.exited.then((_) {
          if (_instance != instance) return;
          _instance = null;
          _runningConfig = null;
          final tail = instance.logTail;
          _set(ShareHostStatus(error: tail.isEmpty ? 'The share core stopped' : tail));
        }));
      });

  @override
  Future<void> stop() => _serial(() async {
        await _stopOrphan();
        final instance = _instance;
        _instance = null;
        _runningConfig = null;
        _responder?.stop();
        _responder = null;
        await instance?.stop();
        await _savePid(null);
        _set(const ShareHostStatus());
      });

  @override
  Future<void> setPairing(DateTime? until) async {
    final r = _responder;
    if (r == null) return;
    r.pairing = until != null && until.isAfter(DateTime.now());
  }

  @override
  Future<ShareHostStatus> status() async => _status;

  @override
  Stream<ShareHostStatus> get statusChanges => _changes.stream;

  @override
  Future<String> deviceName() async {
    try {
      final name = Platform.localHostname.replaceAll(RegExp(r'\.(local|lan|home)$', caseSensitive: false), '');
      if (name.trim().isNotEmpty) return name.trim();
    } catch (_) {}
    return Platform.isMacOS ? 'Mac' : (Platform.isWindows ? 'Windows PC' : 'Linux PC');
  }
}
