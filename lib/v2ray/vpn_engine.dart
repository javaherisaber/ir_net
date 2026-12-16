import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_v2ray/flutter_v2ray.dart';
import 'package:path/path.dart' as p;

import 'elevated_core.dart';
import 'linux_tunnel_setup.dart';
import 'mac_tunnel_helper.dart';
import 'models.dart';
import 'physical_interface.dart';
import 'routing_rules.dart';
import 'share/share_config.dart' show ShareConfig;
import 'share/share_models.dart' show ShareEntry;
import 'share_link.dart';
import 'system_proxy.dart';
import 'windows_tunnel_task.dart';
import 'v2ray_store.dart';
import 'xray_config.dart';
import 'xray_runner.dart';

class VpnException implements Exception {
  const VpnException(this.message, {this.lasting = false});
  final String message;

  /// A reconnect can't fix it (see [EngineStopped.lasting]).
  final bool lasting;

  @override
  String toString() => message;
}

/// Something the engine reports on its own.
sealed class EngineEvent {
  const EngineEvent();
}

/// The connection ended without IRNet asking (the core crashed or was
/// killed), or Android revoked it.
class EngineStopped extends EngineEvent {
  const EngineStopped([this.error])
      : revoked = false,
        lasting = false;

  /// Android took the VPN away: another VPN app started, or the user turned
  /// it off in the system settings. Their choice, so IRNet doesn't take it
  /// back.
  const EngineStopped.revoked()
      : error = null,
        revoked = true,
        lasting = false;

  /// Stopped for a reason a reconnect can't fix ([error] says what): a
  /// shared VPN's hotspot is gone, and comes back with a new password.
  const EngineStopped.lasting(String this.error)
      : revoked = false,
        lasting = true;

  final String? error;
  final bool revoked;
  final bool lasting;
}

class EngineTraffic extends EngineEvent {
  const EngineTraffic({this.uploadSpeed, this.downloadSpeed, this.uploaded, this.downloaded});
  final int? uploadSpeed;
  final int? downloadSpeed;
  final int? uploaded;
  final int? downloaded;
}

/// A VPN found running at launch (Android keeps it in its own process).
class EngineResumed extends EngineEvent {
  const EngineResumed(this.profileId, this.session);
  final String profileId;
  final EngineSession session;
}

/// How to connect: the same for every platform.
class ConnectOptions {
  const ConnectOptions({
    required this.mode,
    this.bypassLan = true,
    this.rules = CompiledRules.empty,
    this.fragment,
    this.bypassApps = const [],
    this.onlyApps = const [],
    this.shareEntry,
  });

  final VpnMode mode;
  final bool bypassLan;
  final CompiledRules rules;

  /// TLS handshake fragmentation, or null for off.
  final FragmentOptions? fragment;

  /// Apps that skip the VPN (Android packages; desktop process names/paths).
  final List<String> bypassApps;

  /// "Only these apps use the VPN" (same kind of names); the others go
  /// direct. When set, [bypassApps] is empty.
  final List<String> onlyApps;

  /// VPN sharing's loopback entry for the share core (lib/v2ray/share), once
  /// sharing was set up.
  final ShareEntry? shareEntry;
}

class EngineSession {
  const EngineSession({this.httpProxy, this.udpProxy, this.socksProxy, required this.systemProxy, this.note});

  /// Local HTTP proxy for IRNet's own requests ("[user:pass@]127.0.0.1:port"),
  /// or null when they already go through the tunnel.
  final String? httpProxy;

  /// Local SOCKS5 proxy ("127.0.0.1:port") whose UDP takes the way the other
  /// apps' UDP takes, for IRNet's UDP probes: Android Tunnel mode, where
  /// IRNet is outside its own VPN. Null elsewhere.
  final String? udpProxy;

  /// Desktop Proxy and Service modes: the local SOCKS5 inbound
  /// ("127.0.0.1:port") other apps can be pointed at.
  final String? socksProxy;
  final bool systemProxy;
  final String? note;
}

/// Platform side of the VPN.
abstract class VpnEngine {
  static VpnEngine forPlatform(V2rayStore store) {
    if (kIsWeb) return const UnsupportedVpnEngine('The VPN needs the desktop or Android app.');
    if (Platform.isAndroid) return AndroidVpnEngine(store);
    if (Platform.isIOS) {
      return const UnsupportedVpnEngine(
          'Connecting isn\'t available on iOS yet. You can still import configs and check that their servers answer.');
    }
    return DesktopVpnEngine(store);
  }

  /// Null when this platform can connect.
  String? get unsupportedReason;

  /// The mode used until the user picks one.
  VpnMode get defaultMode;

  /// [testInterface], looked up now where it can change (Android).
  Future<String?> currentTestInterface();

  /// Starts cores for delay tests; null means TCP-only tests.
  XrayRunner? get testRunner;

  /// Where imported .dat files go; null when geo assets aren't supported.
  Future<Directory?> assetDirectory();

  Stream<EngineEvent> get events;

  /// Connects to [profiles]: one config, or for Auto several, which the
  /// core switches between by latency and health.
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options);

  /// Ends a [connect] that still waits for the VPN to come up (Android): it
  /// throws at once. Nothing otherwise.
  void cancelConnect();

  Future<void> disconnect();

  /// Undoes what a crash left behind (OS proxy, orphaned core).
  Future<void> recover();

  /// Whether a request gets through the VPN right now.
  Future<bool> probe();

  /// In Auto: the outbound tag ("proxy-3") the core is using, when known.
  String? get activeOutboundTag;

  /// Tunnel mode (desktop): the physical interface delay tests bind their
  /// connections to, so they reach servers directly instead of through the
  /// VPN. Null otherwise.
  String? get testInterface;
}

class UnsupportedVpnEngine implements VpnEngine {
  const UnsupportedVpnEngine(this.unsupportedReason);

  @override
  final String unsupportedReason;

  @override
  VpnMode get defaultMode => VpnMode.proxy;

  @override
  XrayRunner? get testRunner => null;

  @override
  Future<Directory?> assetDirectory() async => null;

  @override
  Stream<EngineEvent> get events => const Stream.empty();

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) =>
      Future.error(VpnException(unsupportedReason));

  @override
  void cancelConnect() {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> recover() async {}

  @override
  Future<bool> probe() async => false;

  @override
  String? get activeOutboundTag => null;

  @override
  String? get testInterface => null;

  @override
  Future<String?> currentTestInterface() async => null;
}

// ───────────────────────────── Desktop ─────────────────────────────

/// Windows, macOS, Linux: the bundled core as a child process with SOCKS and
/// HTTP inbounds on localhost, and the OS proxy pointed at them.
class DesktopVpnEngine implements VpnEngine {
  DesktopVpnEngine(this.store, {SystemProxy? proxy, String? binary})
      : _proxy = proxy ?? SystemProxy.forPlatform(),
        _binary = binary ?? XrayBinary.locate();

  final V2rayStore store;
  final SystemProxy? _proxy;
  final String? _binary;
  final _events = StreamController<EngineEvent>.broadcast();

  XrayInstance? _instance;
  Map<String, dynamic>? _snapshot;
  bool _stopping = false;

  /// The live connection's local HTTP inbound (health checks go through it).
  int? _httpPort;

  /// Independent control path for comparing the OS route with the VPN in TUN mode.
  String? get diagnosticProxy => _httpPort == null ? null : '127.0.0.1:$_httpPort';

  /// Tunnel mode: the interface the default route used before the tunnel.
  String? _tunnelInterface;

  @override
  String? get testInterface => _instance == null ? null : _tunnelInterface;

  @override
  Future<String?> currentTestInterface() async => testInterface;

  static const preferredSocksPort = 10808;
  static const preferredHttpPort = 10809;

  @override
  String? get unsupportedReason => _binary == null ? XrayBinary.missingMessage : null;

  /// Everything goes through the VPN; Proxy is one tap away in the settings.
  @override
  VpnMode get defaultMode => VpnMode.tunnel;

  @override
  Future<Directory?> assetDirectory() async {
    final dir = Directory(p.join((await ProcessXrayRunner.workDir()).path, 'assets'));
    await dir.create(recursive: true);
    return dir;
  }

  @override
  XrayRunner? get testRunner => _binary == null ? null : _LazyAssetRunner(this);

  Future<ProcessXrayRunner> _runner() async =>
      ProcessXrayRunner(_binary!, assetDir: (await assetDirectory())!.path);

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    if (_binary == null) throw const VpnException(XrayBinary.missingMessage);
    await disconnect();
    if (options.mode == VpnMode.tunnel) {
      // Read before the tunnel takes the default route over.
      _tunnelInterface = await PhysicalInterface.find();
      return _connectTunnel(profiles, options);
    }
    final bypassLan = options.bypassLan;
    final rules = options.rules;
    final socks = await LocalPorts.pick(preferredSocksPort);
    final http = await LocalPorts.pick(preferredHttpPort, avoid: {socks});
    final config = XrayConfigBuilder.connection(profiles.first,
        socksPort: socks,
        httpPort: http,
        bypassLan: bypassLan,
        rules: rules,
        balanced: profiles,
        fragment: options.fragment,
        bypassApps: options.bypassApps,
        onlyApps: _withSelf(options.onlyApps),
        shareEntry: options.shareEntry);

    final XrayInstance instance;
    try {
      instance = await (await _runner()).start(XrayConfigBuilder.encode(config), label: 'vpn');
    } on XrayStartException catch (e) {
      throw VpnException(e.message);
    }
    if (!await LocalPorts.waitFor(http, instance)) {
      final tail = instance.logTail;
      await instance.stop();
      throw VpnException(tail.isEmpty ? 'The Xray core stopped right after starting' : 'Xray: $tail');
    }
    _instance = instance;
    _httpPort = http;
    unawaited(instance.exited.then((_) => _onExit(instance)));

    String? note;
    var systemProxy = false;
    // Service mode: just the local proxy, the OS proxy stays as it is.
    final proxy = options.mode == VpnMode.service ? null : _proxy;
    if (proxy != null) {
      try {
        _snapshot = await proxy.snapshot();
        // Saved before touching anything, so a crash can be undone at next launch.
        await store.saveRecovery({'pid': instance.pid, 'httpPort': http, 'proxy': _snapshot});
        await proxy.apply(httpPort: http, socksPort: socks, bypassLan: bypassLan, rules: rules);
        systemProxy = true;
      } catch (e) {
        _snapshot = null;
        await store.saveRecovery({'pid': instance.pid});
        note = 'The system proxy wasn\'t set ($e). Apps can still use HTTP proxy 127.0.0.1:$http '
            'or SOCKS5 127.0.0.1:$socks.';
      }
    } else {
      await store.saveRecovery({'pid': instance.pid});
    }
    return EngineSession(
        httpProxy: '127.0.0.1:$http', socksProxy: '127.0.0.1:$socks', systemProxy: systemProxy, note: note);
  }

  /// "Only these apps": IRNet itself too, so its own checks (IP location,
  /// leaks) see the VPN the chosen apps get.
  static List<String> _withSelf(List<String> apps) {
    if (apps.isEmpty) return apps;
    final exe = Platform.resolvedExecutable;
    final String self;
    final bundle = exe.indexOf('.app/');
    if (Platform.isMacOS && bundle > 0) {
      self = exe.substring(0, bundle + 5); // the app bundle, as a folder rule
    } else {
      self = p.basename(exe);
    }
    return apps.contains(self) ? apps : [...apps, self];
  }

  /// Tunnel mode: the core runs with admin rights (one prompt) and takes
  /// over the system's routes; nothing else needs a proxy setting.
  Future<EngineSession> _connectTunnel(List<V2rayProfile> candidates, ConnectOptions options) async {
    final binary = _binary!;
    if (Platform.isWindows && !File(p.join(File(binary).parent.path, 'wintun.dll')).existsSync()) {
      throw const VpnException('wintun.dll is missing next to xray.exe, so tunnel mode can\'t start. '
          'Run "dart run tool/fetch_xray.dart windows" and rebuild.');
    }
    final os = Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux');
    final http = await LocalPorts.pick(preferredHttpPort);
    final pinned = await pinServerAddresses(candidates);
    final profiles = pinned.profiles;
    final resolved = Platform.isLinux && await _linuxResolvedActive();
    final config = XrayConfigBuilder.tunnel(profiles.first,
        httpPort: http,
        os: os,
        bypassLan: options.bypassLan,
        rules: options.rules,
        hosts: pinned.hosts,
        linuxResolved: resolved,
        balanced: profiles,
        fragment: options.fragment,
        bypassApps: options.bypassApps,
        onlyApps: _withSelf(options.onlyApps),
        shareEntry: options.shareEntry);

    final work = await ProcessXrayRunner.workDir();
    await _cleanOldTunnelDirs(work);
    final dir = Directory(p.join(work.path, 'tunnel-${DateTime.now().millisecondsSinceEpoch}'));
    late final XrayInstance instance;
    final encoded = XrayConfigBuilder.encode(config);
    final assets = (await assetDirectory())!.path;
    Map<String, dynamic> recovery;
    // Each OS gets a one-time setup (one prompt) so later connects don't ask;
    // where that isn't possible, the core starts elevated with a prompt.
    Future<XrayInstance> promptEveryTime() => ElevatedCoreLauncher().start(
          binary: binary,
          config: encoded,
          assetDir: assets,
          controlDir: dir,
          dnsServers: XrayConfigBuilder.tunDnsServers,
        );
    try {
      if (Platform.isMacOS) {
        // A root helper behind a sudoers rule for this user.
        final helper = MacTunnelHelper();
        if (!await helper.isReady(binary)) await helper.install(binary);
        instance = await helper.startCore(
            config: encoded, assetDir: assets, dnsServices: await MacSystemProxy().services());
        recovery = {'macHelper': true};
      } else if (Platform.isWindows && await WindowsTunnelTask().userIsAdmin()) {
        // A scheduled task with the user's full rights, started without UAC.
        final task = WindowsTunnelTask();
        if (!await task.isReady(binary)) await task.install(binary);
        instance = await task.startCore(config: encoded, assetDir: assets);
        recovery = {'windowsTask': true};
      } else if (Platform.isLinux) {
        // No root at all: a copy of the core with just the network capabilities.
        try {
          final setup = LinuxTunnelSetup();
          if (!await setup.isReady(binary)) await setup.install(binary);
          instance = await ProcessXrayRunner(LinuxTunnelSetup.xrayPath, assetDir: assets)
              .start(encoded, label: 'tunnel');
          recovery = {'pid': instance.pid};
        } on LinuxTunnelSetupUnavailable catch (e) {
          debugPrint('V2Ray: password-free tunnel unavailable ($e); asking each time');
          instance = await promptEveryTime();
          recovery = {'tunnelDir': dir.path};
        }
      } else {
        instance = await promptEveryTime();
        recovery = {'tunnelDir': dir.path};
      }
    } on XrayStartException catch (e) {
      throw VpnException(e.message);
    } on SystemProxyException catch (e) {
      throw VpnException(e.message);
    }
    await store.saveRecovery(recovery);
    // pkexec prompts after the helper starts, so allow time to type a password.
    final timeout = Duration(seconds: Platform.isLinux ? 120 : 30);
    if (!await LocalPorts.waitFor(http, instance, timeout: timeout)) {
      final tail = instance.logTail;
      await instance.stop();
      await store.saveRecovery(null);
      throw VpnException(tail.isEmpty ? 'Tunnel mode did not start' : 'Xray: $tail');
    }
    _instance = instance;
    _httpPort = http;
    unawaited(instance.exited.then((_) => _onExit(instance)));
    return EngineSession(
      systemProxy: false,
      note: Platform.isLinux && !resolved
          ? 'System DNS isn\'t sent through the tunnel here (it needs systemd-resolved), so name lookups '
              'may go to your network\'s DNS server.'
          : null,
    );
  }

  /// Each server name's addresses from its last lookup that worked.
  static final _knownAddresses = <String, List<String>>{};

  @visibleForTesting
  static void forgetKnownAddresses() => _knownAddresses.clear();

  /// The servers' addresses, looked up while DNS still works normally, so
  /// the core never needs the tunnel to find its own servers. A name that
  /// doesn't resolve in time keeps the addresses it had last time: an
  /// automatic reconnect starts when the line is at its worst, and once a
  /// lookup there took 21 s against the 8 s allowed. In Auto, servers with
  /// no address at all are left out.
  @visibleForTesting
  static Future<({List<V2rayProfile> profiles, Map<String, List<String>> hosts})> pinServerAddresses(
      List<V2rayProfile> profiles,
      {Future<List<InternetAddress>> Function(String host) lookup = InternetAddress.lookup,
      Duration timeout = const Duration(seconds: 8)}) async {
    final hosts = <String, List<String>>{};
    final kept = <V2rayProfile>[];
    final names = {
      for (final p in profiles)
        if (ShareLinkParser.parseIpv4(p.address) == null && !p.address.contains(':')) p.address,
    };
    await Future.wait(names.map((name) async {
      try {
        final found = await lookup(name).timeout(timeout);
        if (found.isNotEmpty) {
          hosts[name] = _knownAddresses[name] = [for (final a in found) a.address];
          return;
        }
      } catch (_) {}
      final known = _knownAddresses[name];
      if (known != null) {
        debugPrint('V2Ray: $name did not resolve; using its last known addresses');
        hosts[name] = known;
      }
    }));
    for (final p in profiles) {
      final literal = ShareLinkParser.parseIpv4(p.address) != null || p.address.contains(':');
      if (literal || hosts.containsKey(p.address)) kept.add(p);
    }
    if (kept.isEmpty) {
      final name = profiles.first.address;
      throw VpnException(profiles.length == 1
          ? 'Couldn\'t look up the server address $name. Check your internet connection.'
          : 'Couldn\'t look up any of the servers\' addresses. Check your internet connection.');
    }
    return (profiles: kept, hosts: hosts);
  }

  @override
  Future<bool> probe() async {
    final port = _httpPort;
    if (port == null || _instance == null || _instance!.hasExited) return false;
    return probeThroughProxy('127.0.0.1:$port');
  }

  @override
  String? get activeOutboundTag => _instance?.lastOutboundTag;

  static Future<bool> _linuxResolvedActive() async {
    try {
      final active = await Process.run('systemctl', ['is-active', 'systemd-resolved']);
      final tool = await Process.run('which', ['resolvectl']);
      return active.stdout.toString().trim() == 'active' && tool.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _cleanOldTunnelDirs(Directory work) async {
    await for (final e in work.list()) {
      if (e is Directory && p.basename(e.path).startsWith('tunnel-') && File(p.join(e.path, 'exited')).existsSync()) {
        try {
          await e.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<void> _restoreProxy() async {
    final snapshot = _snapshot;
    _snapshot = null;
    if (snapshot == null || _proxy == null) return;
    try {
      await _proxy.restore(snapshot);
    } catch (e) {
      debugPrint('V2Ray: could not restore the system proxy: $e');
    }
  }

  Future<void> _onExit(XrayInstance instance) async {
    if (_stopping || !identical(_instance, instance)) return;
    _instance = null;
    await _restoreProxy();
    await store.saveRecovery(null);
    final tail = instance.logTail;
    _events.add(EngineStopped(tail.isEmpty ? 'The Xray core stopped' : 'The Xray core stopped: $tail'));
  }

  @override
  void cancelConnect() {}

  @override
  Future<void> disconnect() async {
    _stopping = true;
    _httpPort = null;
    _tunnelInterface = null;
    try {
      await _restoreProxy();
      await _instance?.stop();
    } finally {
      _instance = null;
      _stopping = false;
      await store.saveRecovery(null);
    }
  }

  @override
  Future<void> recover() async {
    final record = await store.loadRecovery();
    if (record == null) return;
    // The helpers stop the core by themselves once IRNet is gone; make sure.
    if (record['macHelper'] == true && MacTunnelHelper.isInstalled) {
      try {
        await MacTunnelHelper().stopCore();
      } catch (_) {}
    }
    if (record['windowsTask'] == true) await WindowsTunnelTask().stopCore();
    final tunnel = record['tunnelDir'] as String?;
    if (tunnel != null && Directory(tunnel).existsSync()) {
      // The privileged helper stops by itself once IRNet is gone; make sure.
      try {
        await File(p.join(tunnel, 'stop')).writeAsString('stop');
      } catch (_) {}
    }
    final snapshot = record['proxy'];
    final port = (record['httpPort'] as num?)?.toInt();
    if (snapshot is Map && _proxy != null && port != null) {
      try {
        // Only undo it if the proxy still points at the dead core.
        if (await _proxy.pointsAt(port)) await _proxy.restore(snapshot.cast<String, dynamic>());
      } catch (e) {
        debugPrint('V2Ray: proxy recovery failed: $e');
      }
    }
    final pid = (record['pid'] as num?)?.toInt();
    if (pid != null && await _isOurCore(pid)) Process.killPid(pid);
    await store.saveRecovery(null);
  }

  /// Guards against killing an unrelated process that reused the pid.
  static Future<bool> isOurCore(int pid) => _isOurCore(pid);

  static Future<bool> _isOurCore(int pid) async {
    try {
      if (Platform.isWindows) {
        final r = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/NH']);
        return r.stdout.toString().toLowerCase().contains('xray.exe');
      }
      final r = await Process.run('ps', ['-p', '$pid', '-o', 'comm=']);
      return r.stdout.toString().toLowerCase().contains('xray');
    } catch (_) {
      return false;
    }
  }
}

/// Resolves the asset directory on first use.
class _LazyAssetRunner implements XrayRunner {
  _LazyAssetRunner(this.engine);
  final DesktopVpnEngine engine;

  @override
  Future<XrayInstance> start(String config, {String label = 'core'}) async =>
      (await engine._runner()).start(config, label: label);
}

// ───────────────────────────── Android ─────────────────────────────

/// Android: flutter_v2ray's VpnService (libv2ray + tun2socks) carries the
/// device's traffic. IRNet itself is excluded from that tunnel by the
/// plugin, so its own requests go through the core's local HTTP inbound
/// (password-protected, since any app could reach it).
class AndroidVpnEngine implements VpnEngine {
  AndroidVpnEngine(this.store);
  final V2rayStore store;

  final _events = StreamController<EngineEvent>.broadcast();
  FlutterV2ray? _plugin;
  Completer<bool>? _waitingForConnect;

  /// Why the VPN gave up while [connect] waited for it.
  String? _connectError;
  bool _running = false;
  bool _initialized = false;

  @override
  String? get unsupportedReason => null;

  @override
  VpnMode get defaultMode => VpnMode.tunnel;

  @override
  XrayRunner? get testRunner => ChannelXrayRunner();

  @override
  Future<Directory?> assetDirectory() async {
    final path = await ChannelXrayRunner.assetDir();
    if (path == null) return null;
    final dir = Directory(path);
    await dir.create(recursive: true);
    return dir;
  }

  @override
  Stream<EngineEvent> get events => _events.stream;

  /// The VPN's status, per engine (VpnStatusStream.kt). flutter_v2ray's own
  /// status stream shares one sink between engines, and an old activity's
  /// teardown silences a new one: connects then time out on a working VPN.
  static const _statusChannel = EventChannel('ir_net/vpn_status');
  StreamSubscription<dynamic>? _status;

  void _onStatusEvent(dynamic e) {
    if (e is! Map) return;
    int n(Object? v) => v is int ? v : int.tryParse('$v') ?? 0;
    _onStatus(
        V2RayStatus(
          duration: '${e['duration'] ?? ''}',
          uploadSpeed: n(e['uploadSpeed']),
          downloadSpeed: n(e['downloadSpeed']),
          upload: n(e['upload']),
          download: n(e['download']),
          state: '${e['state'] ?? 'DISCONNECTED'}',
        ),
        revoked: e['revoked'] == true,
        joining: e['joining'] == true,
        stopError: e['stopError'] is String && (e['stopError'] as String).isNotEmpty ? e['stopError'] as String : null);
  }

  Future<FlutterV2ray> _ensurePlugin() async {
    _status ??= _statusChannel.receiveBroadcastStream().listen(_onStatusEvent, onError: (Object e) {
      debugPrint('V2Ray: status stream failed: $e');
    });
    // Status comes from _statusChannel instead.
    final plugin = _plugin ??= FlutterV2ray(onStatusChanged: (_) {});
    if (!_initialized) {
      await plugin.initializeV2Ray(
        notificationIconResourceType: 'mipmap',
        notificationIconResourceName: 'ic_launcher',
      );
      _initialized = true;
    }
    return plugin;
  }

  /// [revoked]: the plugin's onRevoke stopped the VPN (VpnStatusStream.kt).
  /// [joining]: it runs, but isn't on the hotspot a shared VPN comes over
  /// yet, so nothing gets through. [stopError]: it stopped for good, and why
  /// (that hotspot is gone: flutter_v2ray patch 6).
  void _onStatus(V2RayStatus status, {bool revoked = false, bool joining = false, String? stopError}) {
    final connected = status.state == 'CONNECTED';
    if (connected && joining) return; // still connecting
    if (connected) {
      _reports++;
      _watchSilence();
      final waiting = _waitingForConnect;
      if (waiting != null && !waiting.isCompleted) waiting.complete(true);
      if (!_running && waiting == null) unawaited(_resume());
      _events.add(EngineTraffic(
        uploadSpeed: status.uploadSpeed,
        downloadSpeed: status.downloadSpeed,
        uploaded: status.upload,
        downloaded: status.download,
      ));
    } else if (status.state == 'DISCONNECTED' && stopError != null && _waitingForConnect != null) {
      // Gave up while connecting: the connect fails with why.
      _connectError = stopError;
      final waiting = _waitingForConnect!;
      if (!waiting.isCompleted) waiting.complete(false);
    } else if (status.state == 'DISCONNECTED' && _running && _waitingForConnect == null) {
      _silence?.cancel();
      _running = false;
      unawaited(store.saveRecovery(null));
      _events.add(revoked
          ? const EngineStopped.revoked()
          : (stopError != null ? EngineStopped.lasting(stopError) : const EngineStopped()));
    }
  }

  /// How long the VPN service may stay silent before IRNet looks for its
  /// process: it reports about every second while it runs.
  @visibleForTesting
  static Duration statusSilence = const Duration(seconds: 6);
  Timer? _silence;

  /// Status reports so far, to notice one that comes in during a check.
  int _reports = 0;

  /// When this connection started, so Android's record of an older VPN
  /// process's end isn't taken for this one's (VpnProcess.kt).
  DateTime? _since;

  /// Android can kill the VPN's own process (low memory), or the core in it
  /// can crash, and then it says nothing at all, not even that it stopped:
  /// after [statusSilence] without a report, IRNet asks Android whether the
  /// process is still there, and reports the VPN stopped if not (so the
  /// app starts it again). Silence alone proves nothing: Android holds back
  /// broadcasts to an app in the background while the VPN runs on.
  void _watchSilence() {
    _silence?.cancel();
    _silence = Timer(statusSilence, () => unawaited(_checkSilence()));
  }

  Future<void> _checkSilence() async {
    if (!_running || _waitingForConnect != null) return;
    final reports = _reports;
    Map<String, Object?>? process;
    try {
      process = await _native.invokeMapMethod<String, Object?>(
          'vpnProcess', {'since': _since?.millisecondsSinceEpoch});
    } catch (_) {
      process = null;
    }
    // It reported meanwhile (which watches again), or IRNet stopped it.
    if (!_running || _waitingForConnect != null || _reports != reports) return;
    if (process?['state'] != 'killed') {
      // Running, or it stopped the VPN itself first, and its own report of
      // why (another VPN app took over, say) is still on its way.
      _watchSilence();
      return;
    }
    _running = false;
    unawaited(store.saveRecovery(null));
    _events.add(EngineStopped(killedReason(process?['reason'] as String?)));
  }

  /// Why the VPN's process ended, as Android tells it (VpnProcess.kt).
  @visibleForTesting
  static String killedReason(String? reason) => switch (reason) {
        'memory' => 'Android closed the VPN to free memory',
        'crash' => 'The VPN core crashed',
        'anr' => 'The VPN core stopped responding',
        _ => 'The VPN\'s process was killed',
      };

  /// The VPN service outlives the UI; pick it back up after a restart.
  Future<void> _resume() async {
    final record = await store.loadRecovery();
    final id = record?['profileId'] as String?;
    final proxy = record?['httpProxy'] as String?;
    if (id == null || proxy == null || _running) return;
    final udp = record?['udpProxy'] as String?;
    _running = true;
    _since = DateTime.now();
    _events.add(EngineResumed(
        id, EngineSession(httpProxy: proxy, udpProxy: udp == null || udp.isEmpty ? null : udp, systemProxy: true)));
  }

  @override
  Future<bool> probe() async {
    if (!_running || _plugin == null) return false;
    try {
      return await _plugin!.getConnectedServerDelay(url: XrayConfigBuilder.probeUrl) > 0;
    } catch (_) {
      return false;
    }
  }

  @override
  String? get activeOutboundTag => null;

  /// IRNet is outside its own VPN on Android: tests already go direct.
  /// (Except with cloned apps, see [currentTestInterface].)
  @override
  String? get testInterface => null;

  static const _native = MethodChannel('ir_net/xray');

  /// The VPN runs in Xray TUN mode, which keeps no app out (cloned apps).
  bool _xrayTun = false;

  /// In Xray TUN mode IRNet is inside its own VPN, so delay tests leave by
  /// the physical interface, as on desktop in Tunnel mode.
  @override
  Future<String?> currentTestInterface() async {
    if (!_running || !_xrayTun) return null;
    try {
      return await _native.invokeMethod<String>('physicalInterface');
    } catch (_) {
      return null;
    }
  }

  /// Whether this phone has cloned apps (Samsung Dual Messenger) that only
  /// Xray TUN mode can bring into the VPN, and supports that mode.
  static Future<bool> _clonedApps() async {
    try {
      return await _native.invokeMethod<bool>('cloneProfile') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// App ids (uid without the user) of [packages], for Xray's per-app rule.
  static Future<List<String>> _appIds(List<String> packages) async {
    try {
      return await _native.invokeListMethod<String>('appIds', {'packages': packages}) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    final profile = profiles.first;
    final bypassLan = options.bypassLan;
    final rules = options.rules;
    final plugin = await _ensurePlugin();
    final tunnel = options.mode == VpnMode.tunnel;
    if (tunnel && !await plugin.requestPermission()) {
      throw const VpnException('Android\'s VPN permission was not granted');
    }
    if (_running) await disconnect();

    final socks = await LocalPorts.pick(10808);
    final http = await LocalPorts.pick(10809, avoid: {socks});
    final random = Random.secure();
    final pass = List.generate(16, (_) => random.nextInt(16).toRadixString(16)).join();
    // Samsung keeps cloned apps out of a VPN with any app list, so with
    // clones Xray reads the VPN itself and the app lists move into it.
    final xrayTun = tunnel && await _clonedApps();
    final share = options.shareEntry;
    final Map<String, dynamic> config;
    if (xrayTun) {
      final pinned = await DesktopVpnEngine.pinServerAddresses(profiles);
      config = XrayConfigBuilder.androidTunnel(pinned.profiles.first,
          socksPort: socks,
          httpPort: http,
          bypassLan: bypassLan,
          rules: rules,
          httpAuth: (user: 'irnet', pass: pass),
          hosts: pinned.hosts,
          balanced: pinned.profiles,
          fragment: options.fragment,
          bypassAppIds: options.bypassApps.isEmpty ? const [] : await _appIds(options.bypassApps),
          onlyAppIds: options.onlyApps.isEmpty ? const [] : await _appIds(options.onlyApps),
          shareEntry: share);
    } else {
      config = XrayConfigBuilder.connection(profile,
          socksPort: socks,
          httpPort: http,
          bypassLan: bypassLan,
          rules: rules,
          httpAuth: (user: 'irnet', pass: pass),
          balanced: profiles,
          fragment: options.fragment,
          shareEntry: share);
    }
    // Apps that skip the VPN, or the only ones in it, by package (Android's
    // per-app lists); in Xray TUN mode Xray routes by app instead.
    final perApp = tunnel && !xrayTun;
    final blockedApps = perApp && options.bypassApps.isNotEmpty ? options.bypassApps : null;
    final allowedApps = perApp && options.onlyApps.isNotEmpty ? options.onlyApps : null;

    // Keep LAN and plain IP exclusions out of the tunnel altogether. While
    // sharing, Xray TUN mode keeps LAN out regardless: IRNet is inside its
    // own VPN there, and the share's answers to devices on this hotspot or
    // Wi-Fi must not loop into it.
    final excluded = [
      if (bypassLan || (xrayTun && share != null)) ...XrayConfigBuilder.lanCidrs.where((c) => !c.contains(':')),
      ...rules.osIps.where((c) => !c.contains(':')),
    ];
    final routes = excluded.isEmpty ? null : XrayConfigBuilder.ipv4RoutesExcluding(excluded);

    // A VPN shared over the sharing device's own hotspot: the VPN joins
    // that hotspot and carries the share's WireGuard over it only.
    final shared = profile.share;
    if (shared != null && shared.wifi != null) {
      ShareConfig.markHotspotRelay(config, hostId: shared.hostId, wifi: shared.wifi!);
    }

    _connectError = null;
    final waiting = _waitingForConnect = Completer<bool>();
    _since = DateTime.now();
    try {
      await plugin.startV2Ray(
        remark: profiles.length > 1 ? 'Auto (${profiles.length} servers)' : profile.name,
        config: XrayConfigBuilder.encode(config),
        bypassSubnets: tunnel ? routes : null,
        blockedApps: blockedApps,
        allowedApps: allowedApps,
        // Proxy mode: only the local proxy runs; apps use it if set to.
        proxyOnly: !tunnel,
        notificationDisconnectButtonName: 'Disconnect',
      );
      // Joining the sharing device's hotspot gets a minute (ShareWifiRelay
      // gives up before this, and says why): Android may have to look for it
      // or ask the user.
      final limit = Duration(seconds: shared?.wifi != null ? 70 : 20);
      final ok = await waiting.future.timeout(limit, onTimeout: () => false);
      if (!ok) {
        await plugin.stopV2Ray();
        final error = _connectError;
        throw error != null
            ? VpnException(error, lasting: true)
            : const VpnException('The VPN didn\'t come up. The server may be unreachable or the config wrong.');
      }
    } finally {
      _waitingForConnect = null;
    }
    _running = true;
    _watchSilence();
    _xrayTun = xrayTun;
    final httpProxy = 'irnet:$pass@127.0.0.1:$http';
    // The apps' UDP reaches Xray's SOCKS inbound through tun2socks; IRNet's
    // UDP probes go the same way (Tunnel mode only: in Proxy mode the apps'
    // UDP doesn't use the VPN at all).
    final udpProxy = tunnel ? '127.0.0.1:$socks' : null;
    await store.saveRecovery({'profileId': profile.id, 'httpProxy': httpProxy, 'udpProxy': udpProxy});
    // What the Quick Settings tile starts when the app isn't running
    // (VpnTileService.kt): this connection, exactly.
    await store.saveQuickConnect({
      'remark': profiles.length > 1 ? 'Auto (${profiles.length} servers)' : profile.name,
      'config': XrayConfigBuilder.encode(config),
      'blockedApps': blockedApps,
      'allowedApps': allowedApps,
      'bypassSubnets': tunnel ? routes : null,
      'proxyOnly': !tunnel,
      'profileId': profile.id,
      'httpProxy': httpProxy,
      'udpProxy': udpProxy,
    });
    return EngineSession(
      httpProxy: httpProxy,
      udpProxy: udpProxy,
      systemProxy: tunnel,
      note: tunnel
          ? null
          : 'Proxy mode: only apps set to use the SOCKS5 proxy 127.0.0.1:$socks go through the VPN.',
    );
  }

  @override
  void cancelConnect() {
    final waiting = _waitingForConnect;
    if (waiting != null && !waiting.isCompleted) waiting.complete(false);
  }

  @override
  Future<void> disconnect() async {
    _running = false;
    _silence?.cancel();
    await store.saveRecovery(null);
    if (_plugin != null) await _plugin!.stopV2Ray();
  }

  @override
  Future<void> recover() async {
    // Registers the status receiver, so a VPN still running reports in.
    try {
      await _ensurePlugin();
    } catch (e) {
      debugPrint('V2Ray: plugin init failed: $e');
    }
  }
}

/// One request to the probe URL through the local HTTP proxy at [proxy].
Future<bool> probeThroughProxy(String proxy, {Duration timeout = const Duration(seconds: 10)}) async {
  final client = HttpClient()
    ..findProxy = ((_) => 'PROXY $proxy')
    ..connectionTimeout = timeout;
  try {
    final request = await client.getUrl(Uri.parse(XrayConfigBuilder.probeUrl)).timeout(timeout);
    final response = await request.close().timeout(timeout);
    await response.drain<void>().timeout(timeout);
    return response.statusCode >= 200 && response.statusCode < 400;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}
