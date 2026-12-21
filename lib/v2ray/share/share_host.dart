import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../vpn_engine.dart' show DesktopVpnEngine;
import '../xray_runner.dart';
import 'share_models.dart';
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
    this.hotspot = false,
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

  /// Android: keep IRNet's own hotspot on for the other devices.
  final bool hotspot;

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
        'hotspot': hotspot,
      };
}

/// IRNet's own hotspot on this (sharing) device, as the share service
/// reports it (ShareHotspot.kt).
@immutable
class ShareHotspotStatus {
  const ShareHotspotStatus({this.state = 'off', this.wifi, this.reason, this.iface});

  /// "off", "starting", "on" or "failed".
  final String state;

  /// Its name and password, while on.
  final ShareWifi? wifi;

  /// Why it isn't on: "permission", "location" (Android 12 and older need
  /// the location switch on), "wifi" (this phone is on Wi-Fi and can't run a
  /// hotspot beside it), "busy" (the phone's own hotspot is on), "stopped"
  /// (turned off outside IRNet), "unsupported", "no_channel", "disallowed"
  /// or "error".
  final String? reason;

  /// Its network interface, while on: its address is the hotspot's even
  /// where the name looks like Wi-Fi (wlan0 on phones that can't run a
  /// hotspot beside Wi-Fi).
  final String? iface;

  bool get on => state == 'on' && wifi != null;
  bool get starting => state == 'starting';

  static ShareHotspotStatus fromMap(Object? m) {
    if (m is! Map) return const ShareHotspotStatus();
    final state = m['state'] is String ? m['state'] as String : 'off';
    return ShareHotspotStatus(
      state: state,
      wifi: state == 'on' ? ShareWifi.from(m['ssid'] as String?, m['pass'] as String?, m['security'] as String?) : null,
      reason: m['reason'] is String ? m['reason'] as String : null,
      iface: state == 'on' && m['iface'] is String && (m['iface'] as String).isNotEmpty ? m['iface'] as String : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ShareHotspotStatus &&
      other.state == state &&
      other.wifi == wifi &&
      other.reason == reason &&
      other.iface == iface;

  @override
  int get hashCode => Object.hash(state, wifi, reason, iface);
}

/// Whether IRNet may turn its hotspot on (Android).
@immutable
class HotspotAccess {
  const HotspotAccess({
    required this.permission,
    this.supported = true,
    this.needsLocation = false,
    this.locationOn = true,
  });

  /// "granted", "notDetermined", "denied", or "blocked" (denied for good:
  /// only IRNet's settings page can allow it now).
  final String permission;
  final bool supported;

  /// Android 12 and older start a hotspot only with the location switch on.
  final bool needsLocation;
  final bool locationOn;

  bool get granted => permission == 'granted';
  bool get ready => supported && granted && (!needsLocation || locationOn);

  static HotspotAccess fromMap(Map<Object?, Object?> m) => HotspotAccess(
        permission: m['permission'] is String ? m['permission'] as String : 'notDetermined',
        supported: m['supported'] != false,
        needsLocation: m['needsLocation'] == true,
        locationOn: m['locationOn'] != false,
      );
}

/// How joining another device's hotspot went (to pair over it).
@immutable
class WifiJoin {
  const WifiJoin({required this.joined, this.reason, this.addresses = const [], this.gateway});
  const WifiJoin.failed(String this.reason)
      : joined = false,
        addresses = const [],
        gateway = null;

  final bool joined;

  /// Why not: "wifi_off", "unavailable" (not found, or the user said no),
  /// "cancelled", "unsupported" or "error".
  final String? reason;

  /// This device's addresses there, as "192.168.43.5/24".
  final List<String> addresses;

  /// The hotspot's router: the sharing device.
  final String? gateway;

  /// Whether [ip] is on the joined hotspot's subnet.
  bool reaches(String ip) {
    final target = _ipv4(ip);
    if (target == null) return false;
    for (final a in addresses) {
      final slash = a.indexOf('/');
      final own = _ipv4(slash < 0 ? a : a.substring(0, slash));
      final bits = slash < 0 ? 32 : int.tryParse(a.substring(slash + 1)) ?? 32;
      if (own == null || bits < 1 || bits > 32) continue;
      final mask = bits == 32 ? 0xffffffff : (0xffffffff << (32 - bits)) & 0xffffffff;
      if ((own & mask) == (target & mask)) return true;
    }
    return false;
  }

  static int? _ipv4(String s) {
    final parts = s.trim().split('.');
    if (parts.length != 4) return null;
    var v = 0;
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return null;
      v = (v << 8) | n;
    }
    return v;
  }
}

@immutable
class ShareHostStatus {
  const ShareHostStatus({
    this.running = false,
    this.vpnOn = false,
    this.error,
    this.stoppedByUser = false,
    this.hotspot = const ShareHotspotStatus(),
  });

  final bool running;

  /// Which core runs: the one into IRNet's VPN, or the one for while it's off.
  final bool vpnOn;

  /// Why the share core isn't running (a port in use, say).
  final String? error;

  /// Android: sharing was stopped from its notification.
  final bool stoppedByUser;

  /// Android: IRNet's own hotspot for the other devices.
  final ShareHotspotStatus hotspot;

  static ShareHostStatus fromMap(Map<Object?, Object?> m) => ShareHostStatus(
        running: m['running'] == true,
        vpnOn: m['vpnOn'] == true,
        error: m['error'] is String && (m['error'] as String).isNotEmpty ? m['error'] as String : null,
        stoppedByUser: m['stoppedByUser'] == true,
        hotspot: m['running'] == true ? ShareHotspotStatus.fromMap(m['hotspot']) : const ShareHotspotStatus(),
      );

  @override
  bool operator ==(Object other) =>
      other is ShareHostStatus &&
      other.running == running &&
      other.vpnOn == vpnOn &&
      other.error == error &&
      other.stoppedByUser == stoppedByUser &&
      other.hotspot == hotspot;

  @override
  int get hashCode => Object.hash(running, vpnOn, error, stoppedByUser, hotspot);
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

  /// Android: opens the hotspot settings (apps can't turn the phone's own
  /// hotspot on).
  bool get canOpenHotspotSettings => false;
  Future<bool> openHotspotSettings() async => false;

  /// Android: IRNet turns a hotspot of its own on while sharing
  /// ([ShareHostStatus.hotspot]), once it may ([hotspotAccess]).
  bool get ownHotspot => false;

  /// Whether IRNet may turn its hotspot on; [request] asks for the
  /// permission when it hasn't got it.
  Future<HotspotAccess?> hotspotAccess({bool request = false}) async => null;
  Future<bool> openLocationSettings() async => false;
  Future<bool> openAppSettings() async => false;

  /// Android: joins another device's hotspot and binds IRNet to it, so
  /// pairing reaches that device ([targets]: its addresses).
  bool get canJoinWifi => false;
  Future<WifiJoin> joinWifi(ShareWifi wifi, {List<String> targets = const []}) async =>
      const WifiJoin.failed('unsupported');

  /// The VPN joins the hotspot next: IRNet stops using it, and leaves it on
  /// Android 10 and later (where the VPN has to be the only one asking for
  /// it). Done once it has.
  Future<void> handOverWifi() async {}

  /// Leaves the joined hotspot. [forget] false keeps the network Android 9
  /// and older saved for it, for the VPN that took over.
  Future<void> releaseWifi({bool forget = true}) async {}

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
  Future<bool> openHotspotSettings() => _open('openHotspotSettings');

  Future<bool> _open(String method) async {
    try {
      return await _channel.invokeMethod<bool>(method) ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  bool get ownHotspot => true;

  @override
  Future<HotspotAccess?> hotspotAccess({bool request = false}) async {
    try {
      final m = await _channel.invokeMapMethod<Object?, Object?>('hotspotAccess', {'request': request});
      return m == null ? null : HotspotAccess.fromMap(m);
    } catch (e) {
      debugPrint('Share: hotspot access check failed: $e');
      return null;
    }
  }

  @override
  Future<bool> openLocationSettings() => _open('openLocationSettings');

  @override
  Future<bool> openAppSettings() => _open('openAppSettings');

  @override
  bool get canJoinWifi => true;

  @override
  Future<WifiJoin> joinWifi(ShareWifi wifi, {List<String> targets = const []}) async {
    try {
      final m = await _channel.invokeMapMethod<Object?, Object?>('joinWifi', {
        'ssid': wifi.ssid,
        'pass': wifi.pass,
        'security': wifi.security,
        'targets': targets,
        'timeoutMs': 60000,
      });
      if (m == null || m['joined'] != true) {
        return WifiJoin.failed(m?['reason'] is String ? m!['reason'] as String : 'error');
      }
      return WifiJoin(
        joined: true,
        addresses: [for (final a in (m['addresses'] as List? ?? const [])) '$a'],
        gateway: m['gateway'] as String?,
      );
    } catch (e) {
      debugPrint('Share: joining ${wifi.ssid} failed: $e');
      return const WifiJoin.failed('error');
    }
  }

  @override
  Future<void> handOverWifi() async {
    try {
      await _channel.invokeMethod('handOverWifi');
    } catch (_) {}
  }

  @override
  Future<void> releaseWifi({bool forget = true}) async {
    try {
      await _channel.invokeMethod('releaseWifi', {'forget': forget});
    } catch (_) {}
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
