import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_v2ray/flutter_v2ray.dart';
import 'package:path/path.dart' as p;

import 'delay_tester.dart';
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

/// A change to a running VPN (its settings, or another server) that didn't
/// work out. The VPN still runs as it was before: nothing went outside it.
class VpnChangeFailed extends VpnException {
  const VpnChangeFailed(super.message);
}

/// Android took the VPN away while it changed (see [EngineStopped.revoked]).
class VpnRevoked extends VpnException {
  const VpnRevoked(super.message);
}

/// [VpnEngine.cancelConnect] ended the connect: Disconnect or another
/// Connect came while it waited. The VPN is off.
class VpnCancelled extends VpnException {
  const VpnCancelled() : super('The connect was cancelled');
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
    this.savedServers = const [],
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

  /// The addresses of every saved server, which a desktop tunnel's DNS
  /// answers in full (see [XrayConfigBuilder.tunnel]).
  final List<String> savedServers;
}

class EngineSession {
  const EngineSession(
      {this.httpProxy, this.udpProxy, this.socksProxy, this.sharePort, required this.systemProxy, this.note});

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

  /// Desktop: where the share entry ([ConnectOptions.shareEntry]) listens,
  /// which isn't its own port while that one was taken.
  final int? sharePort;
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
  ///
  /// While the VPN is on, this changes it: traffic that goes through the VPN
  /// before and after never goes outside it in between (at worst it waits).
  /// When the change doesn't work out the VPN goes on as it was, and this
  /// throws [VpnChangeFailed]. Any other [VpnException] leaves it off.
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options);

  /// The setup a [connect] in [mode] would stop for to ask for the user's
  /// password: with the kill switch, nothing may use the network while that
  /// prompt waits. Throws [VpnException]. macOS only so far: Linux and Windows
  /// still ask during [connect].
  Future<void> prepare(VpnMode mode);

  /// Ends a [connect] that still waits for the VPN to come up (Android): it
  /// throws [VpnCancelled] at once. Nothing otherwise.
  void cancelConnect();

  Future<void> disconnect();

  /// The user may switch to one of [profiles]: looks their servers' addresses
  /// up while the VPN works, where lookups go through it. Once it stops
  /// working, a switch to another server couldn't find that one otherwise.
  Future<void> lookUpAhead(List<V2rayProfile> profiles);

  /// Undoes what a crash left behind (OS proxy, orphaned core).
  Future<void> recover();

  /// Whether a request gets through the VPN right now.
  Future<bool> probe();

  /// The VPN is on but doesn't answer: whether connecting again would help,
  /// because its server answers outside it, at another address say.
  Future<bool> reconnectHelps();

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
  Future<void> prepare(VpnMode mode) async {}

  @override
  void cancelConnect() {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> lookUpAhead(List<V2rayProfile> profiles) async {}

  @override
  Future<void> recover() async {}

  @override
  Future<bool> probe() async => false;

  @override
  Future<bool> reconnectHelps() async => false;

  @override
  String? get activeOutboundTag => null;

  @override
  String? get testInterface => null;

  @override
  Future<String?> currentTestInterface() async => null;
}

// ───────────────────────────── Desktop ─────────────────────────────

/// Starts the desktop cores: Proxy and Service mode's as a child process,
/// Tunnel mode's with the rights it needs. Tests swap it.
@visibleForTesting
class DesktopCores {
  const DesktopCores(this.binary);
  final String binary;

  Future<XrayInstance> local(String config, {required String assetDir}) =>
      ProcessXrayRunner(binary, assetDir: assetDir).start(config, label: 'vpn');

  /// For tests: what tests the servers' addresses, if anything.
  XrayRunner? get tester => null;

  /// macOS: installs or updates the root helper [tunnel] uses (one prompt).
  Future<void> prepareTunnel() async {
    if (!Platform.isMacOS) return;
    final helper = MacTunnelHelper();
    if (!await helper.isReady(binary)) await helper.install(binary);
  }

  /// [recovery] is what undoes it after a crash (DesktopVpnEngine.recover).
  Future<({XrayInstance instance, Map<String, dynamic> recovery})> tunnel(
    String config, {
    required String assetDir,
    required TunnelSlot slot,
  }) async {
    final work = await ProcessXrayRunner.workDir();
    await _cleanOldTunnelDirs(work);
    final dir = Directory(p.join(work.path, 'tunnel-${DateTime.now().millisecondsSinceEpoch}'));
    // Each OS gets a one-time setup (one prompt) so later connects don't ask;
    // where that isn't possible, the core starts elevated with a prompt.
    Future<({XrayInstance instance, Map<String, dynamic> recovery})> promptEveryTime() async => (
          instance: await ElevatedCoreLauncher().start(
            binary: binary,
            config: config,
            assetDir: assetDir,
            controlDir: dir,
            dnsServers: XrayConfigBuilder.tunDnsServers,
          ) as XrayInstance,
          recovery: <String, dynamic>{'tunnelDir': dir.path},
        );
    if (Platform.isMacOS) {
      // A root helper behind a sudoers rule for this user.
      await prepareTunnel();
      final instance = await MacTunnelHelper().startCore(
          config: config, assetDir: assetDir, dnsServices: await MacSystemProxy().services(), slot: slot);
      return (instance: instance, recovery: <String, dynamic>{'macHelper': true});
    }
    if (Platform.isWindows && await WindowsTunnelTask().userIsAdmin()) {
      // A scheduled task with the user's full rights, started without UAC.
      final task = WindowsTunnelTask();
      if (!await task.isReady(binary)) await task.install(binary);
      final instance = await task.startCore(config: config, assetDir: assetDir, slot: slot);
      return (instance: instance, recovery: <String, dynamic>{'windowsTask': true});
    }
    if (Platform.isLinux) {
      // No root at all: a copy of the core with just the network capabilities.
      try {
        final setup = LinuxTunnelSetup();
        if (!await setup.isReady(binary)) await setup.install(binary);
        final instance = await ProcessXrayRunner(LinuxTunnelSetup.xrayPath, assetDir: assetDir)
            .start(config, label: 'tunnel-${slot.name}');
        return (instance: instance, recovery: <String, dynamic>{'pid': instance.pid});
      } on LinuxTunnelSetupUnavailable catch (e) {
        debugPrint('V2Ray: password-free tunnel unavailable ($e); asking each time');
      }
    }
    return promptEveryTime();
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
}

/// A desktop connection that is up.
class _DesktopConnection {
  _DesktopConnection({
    required this.instance,
    required this.mode,
    required this.config,
    required this.httpPort,
    required this.recovery,
    this.profiles = const [],
    this.socksPort,
    this.sharePort,
    this.slot,
    this.tunnelInterface,
  });

  XrayInstance instance;
  final VpnMode mode;

  /// The core's config as it runs, to run it again should a change fail.
  final String config;

  /// What it connects to.
  final List<V2rayProfile> profiles;

  /// The local HTTP inbound (health checks go through it).
  final int httpPort;
  final int? socksPort;
  final int? sharePort;

  /// Tunnel mode: the slot it's in, and the interface the default route uses.
  final TunnelSlot? slot;
  final String? tunnelInterface;

  Map<String, dynamic> recovery;
}

/// Windows, macOS, Linux: the bundled core as a child process with SOCKS and
/// HTTP inbounds on localhost, and the OS proxy pointed at them.
///
/// Changing a connection that is up never opens a gap traffic could leave
/// through as it is:
/// - into or out of a tunnel, the new core comes up beside the old one, which
///   stops once the new one has the traffic;
/// - between Proxy and Service mode, the OS proxy stays on the local ports
///   while the core behind them is restarted, so apps get no connection
///   for that moment rather than a direct one.
class DesktopVpnEngine implements VpnEngine {
  DesktopVpnEngine(this.store, {SystemProxy? proxy, String? binary, @visibleForTesting DesktopCores? cores})
      : _proxy = proxy ?? SystemProxy.forPlatform(),
        _binary = binary ?? XrayBinary.locate(),
        _testCores = cores;

  final V2rayStore store;
  final SystemProxy? _proxy;
  final String? _binary;
  final DesktopCores? _testCores;
  late final DesktopCores _cores = _testCores ?? DesktopCores(_binary!);
  final _events = StreamController<EngineEvent>.broadcast();

  _DesktopConnection? _live;

  /// The user's own OS proxy settings while IRNet's are in force.
  Map<String, dynamic>? _snapshot;
  bool _stopping = false;

  /// [connect] is changing the live connection: it deals with a core that
  /// ends meanwhile.
  bool _changing = false;

  /// Independent control path for comparing the OS route with the VPN in TUN mode.
  String? get diagnosticProxy => switch (_live) { final c? => '127.0.0.1:${c.httpPort}', null => null };

  @override
  String? get testInterface => _live?.tunnelInterface;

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

  Future<String> _assetDir() async => _testCores != null ? '' : (await assetDirectory())!.path;

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    if (_binary == null) throw const VpnException(XrayBinary.missingMessage);
    final tunnel = options.mode == VpnMode.tunnel;
    final live = _live;
    if (live == null || live.instance.hasExited) {
      await disconnect();
      return tunnel ? _startTunnel(profiles, options) : _startLocal(profiles, options);
    }
    _changing = true;
    try {
      if (tunnel) return await _startTunnel(profiles, options, replaces: live);
      if (live.mode == VpnMode.tunnel) return await _startLocal(profiles, options, replaces: live);
      return await _restartLocal(profiles, options, live);
    } catch (e) {
      final message = e is VpnException ? e.message : '$e';
      if (identical(_live, live) && !live.instance.hasExited) throw VpnChangeFailed(message);
      // The old core ended as well: nothing is left to go on with.
      await disconnect();
      throw VpnException(message);
    } finally {
      _changing = false;
      final now = _live?.instance;
      if (now != null && now.hasExited) unawaited(_onExit(now));
    }
  }

  @override
  Future<void> prepare(VpnMode mode) async {
    if (mode != VpnMode.tunnel || _binary == null) return;
    try {
      await _cores.prepareTunnel();
    } on XrayStartException catch (e) {
      throw VpnException(e.message);
    }
  }

  // ───────────────────────────── Proxy and Service mode ─────────────────────────────

  String _localConfig(List<V2rayProfile> profiles, ConnectOptions options,
          {required int socks,
          required int http,
          required int? sharePort,
          required Map<String, List<String>> wireGuardHosts}) =>
      XrayConfigBuilder.encode(XrayConfigBuilder.connection(profiles.first,
          socksPort: socks,
          httpPort: http,
          bypassLan: options.bypassLan,
          rules: options.rules,
          balanced: profiles,
          fragment: options.fragment,
          bypassApps: options.bypassApps,
          onlyApps: _withSelf(options.onlyApps),
          shareEntry: _entryAt(options.shareEntry, sharePort),
          wireGuardHosts: wireGuardHosts));

  /// The share entry's port: a core that comes up beside another one can't
  /// listen on the same.
  static Future<int?> _pickSharePort(ShareEntry? entry, {Set<int> avoid = const {}}) async =>
      entry == null ? null : await LocalPorts.pick(entry.port, avoid: avoid);

  static ShareEntry? _entryAt(ShareEntry? entry, int? port) =>
      entry == null || port == null ? null : (port: port, user: entry.user, pass: entry.pass);

  /// Runs a local core and waits for its HTTP port.
  Future<XrayInstance> _runLocal(String config, int http) async {
    final XrayInstance instance;
    try {
      instance = await _cores.local(config, assetDir: await _assetDir());
    } on XrayStartException catch (e) {
      throw VpnException(e.message);
    }
    if (!await LocalPorts.waitFor(http, instance)) {
      final tail = instance.logTail;
      await instance.stop();
      throw VpnException(tail.isEmpty ? 'The Xray core stopped right after starting' : 'Xray: $tail');
    }
    return instance;
  }

  /// Proxy or Service mode, from nothing or beside the tunnel it [replaces].
  Future<EngineSession> _startLocal(List<V2rayProfile> profiles, ConnectOptions options,
      {_DesktopConnection? replaces}) async {
    final socks = await LocalPorts.pick(preferredSocksPort);
    final http = await LocalPorts.pick(preferredHttpPort, avoid: {socks});
    final sharePort = await _pickSharePort(options.shareEntry, avoid: {socks, http});
    final wireGuardHosts = await wireGuardAddresses(profiles);
    final config = _localConfig(profiles, options,
        socks: socks, http: http, sharePort: sharePort, wireGuardHosts: wireGuardHosts);
    final instance = await _runLocal(config, http);
    final next = _DesktopConnection(
      instance: instance,
      mode: options.mode,
      config: config,
      httpPort: http,
      socksPort: socks,
      sharePort: sharePort,
      recovery: {'pid': instance.pid},
    );
    final String? note;
    try {
      note = await _pointProxyAt(next, options, previous: replaces, keepOnFailure: replaces != null);
    } catch (_) {
      await instance.stop();
      await store.saveRecovery(replaces?.recovery);
      rethrow;
    }
    _adopt(next);
    if (replaces != null) await _retire(replaces);
    return _localSession(next, note);
  }

  /// Between Proxy and Service mode, or either with other settings: the same
  /// ports, which apps may be set to by hand, so the old core has to go first.
  /// The OS proxy stays where it is.
  Future<EngineSession> _restartLocal(
      List<V2rayProfile> profiles, ConnectOptions options, _DesktopConnection live) async {
    final socks = live.socksPort!;
    final http = live.httpPort;
    final sharePort = live.sharePort ?? await _pickSharePort(options.shareEntry, avoid: {socks, http});
    final wireGuardHosts = await wireGuardAddresses(profiles);
    final config = _localConfig(profiles, options,
        socks: socks, http: http, sharePort: sharePort, wireGuardHosts: wireGuardHosts);
    await live.instance.stop();
    final XrayInstance instance;
    try {
      instance = await _runLocal(config, http);
    } on VpnException {
      // As it was. Should that fail too, connect() ends the connection.
      final again = await _runLocal(live.config, http);
      live
        ..instance = again
        ..recovery = {...live.recovery, 'pid': again.pid};
      await store.saveRecovery(live.recovery);
      _adopt(live);
      rethrow;
    }
    final next = _DesktopConnection(
      instance: instance,
      mode: options.mode,
      config: config,
      httpPort: http,
      socksPort: socks,
      sharePort: options.shareEntry == null ? null : sharePort,
      recovery: {'pid': instance.pid},
    );
    final note = await _pointProxyAt(next, options);
    _adopt(next);
    return _localSession(next, note);
  }

  /// Sets the OS proxy for [next], or puts the user's own back in Service
  /// mode, and saves what undoes [next] after a crash. Returns a note when
  /// the proxy couldn't be set, or with [keepOnFailure] throws: a tunnel isn't
  /// given up for a proxy no app would use.
  Future<String?> _pointProxyAt(_DesktopConnection next, ConnectOptions options,
      {_DesktopConnection? previous, bool keepOnFailure = false}) async {
    Future<void> save() => store.saveRecovery({
          ...next.recovery,
          if (previous != null) 'previous': previous.recovery,
        });
    final proxy = _proxy;
    // Service mode: just the local proxy, the OS proxy stays as it is.
    if (options.mode == VpnMode.service || proxy == null) {
      await save();
      await _restoreProxy();
      return null;
    }
    final http = next.httpPort;
    final socks = next.socksPort!;
    final kept = _snapshot;
    try {
      // The user's own settings, not IRNet's from before a change.
      final snapshot = _snapshot ??= await proxy.snapshot();
      // Saved before touching anything, so a crash can be undone at next launch.
      next.recovery = {...next.recovery, 'httpPort': http, 'proxy': snapshot};
      await save();
      await proxy.apply(httpPort: http, socksPort: socks, bypassLan: options.bypassLan, rules: options.rules);
      return null;
    } catch (e) {
      if (keepOnFailure) {
        await _restoreProxy();
        throw VpnException('The system proxy wasn\'t set ($e).');
      }
      if (kept == null) {
        _snapshot = null;
        next.recovery = {'pid': next.instance.pid};
        await save();
      }
      return 'The system proxy wasn\'t set ($e). Apps can still use HTTP proxy 127.0.0.1:$http '
          'or SOCKS5 127.0.0.1:$socks.';
    }
  }

  EngineSession _localSession(_DesktopConnection c, String? note) => EngineSession(
      httpProxy: '127.0.0.1:${c.httpPort}',
      socksProxy: '127.0.0.1:${c.socksPort}',
      sharePort: c.sharePort,
      systemProxy: _snapshot != null && note == null,
      note: note);

  /// [next] is the connection from here on.
  void _adopt(_DesktopConnection next) {
    _live = next;
    final instance = next.instance;
    unawaited(instance.exited.then((_) => _onExit(instance)));
  }

  /// Ends the connection [old] was, now that [_live] has the traffic.
  Future<void> _retire(_DesktopConnection old) async {
    if (_live?.mode != VpnMode.proxy) await _restoreProxy();
    try {
      await old.instance.stop();
    } catch (e) {
      // Nothing uses it any more: no reason to give the new one up.
      debugPrint('V2Ray: the previous core didn\'t stop: $e');
    }
    await store.saveRecovery(_live?.recovery);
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

  // ───────────────────────────── Tunnel mode ─────────────────────────────

  /// Tunnel mode: the core runs with admin rights (one prompt) and takes
  /// over the system's routes; nothing else needs a proxy setting. The
  /// connection it [replaces] runs on until the new tunnel is up.
  Future<EngineSession> _startTunnel(List<V2rayProfile> candidates, ConnectOptions options,
      {_DesktopConnection? replaces}) async {
    if (Platform.isWindows &&
        _testCores == null &&
        !File(p.join(File(_binary!).parent.path, 'wintun.dll')).existsSync()) {
      throw const VpnException('wintun.dll is missing next to xray.exe, so tunnel mode can\'t start. '
          'Run "dart run tool/fetch_xray.dart windows" and rebuild.');
    }
    // Read before the tunnel takes the default route over (and never one of
    // IRNet's own).
    final interface = _testCores != null ? 'eth0' : await PhysicalInterface.find() ?? replaces?.tunnelInterface;
    final slot = replaces?.slot?.other ?? TunnelSlot.first;
    final os = Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux');
    final http = await LocalPorts.pick(preferredHttpPort);
    final sharePort = await _pickSharePort(options.shareEntry, avoid: {http});
    final pinned = await pinServerAddresses(candidates);
    final profiles = pinned.profiles;
    final hosts = {
      ...pinned.hosts,
      if (pinned.hosts.values.any((a) => a.length > 1))
        ...await answeringAddresses(profiles, pinned.hosts, runner: _addressTester, bindInterface: interface),
    };
    final resolved = Platform.isLinux && await _linuxResolvedActive();
    final config = XrayConfigBuilder.encode(XrayConfigBuilder.tunnel(profiles.first,
        httpPort: http,
        os: os,
        bypassLan: options.bypassLan,
        rules: options.rules,
        hosts: hosts,
        linuxResolved: resolved,
        balanced: profiles,
        fragment: options.fragment,
        bypassApps: options.bypassApps,
        onlyApps: _withSelf(options.onlyApps),
        shareEntry: _entryAt(options.shareEntry, sharePort),
        slot: slot,
        serverNames: {...options.savedServers.where(_isName)}.take(1000).toList()));

    final ({XrayInstance instance, Map<String, dynamic> recovery}) started;
    try {
      started = await _cores.tunnel(config, assetDir: await _assetDir(), slot: slot);
    } on XrayStartException catch (e) {
      throw VpnException(e.message);
    } on SystemProxyException catch (e) {
      throw VpnException(e.message);
    }
    final instance = started.instance;
    await store.saveRecovery({...started.recovery, if (replaces != null) 'previous': replaces.recovery});
    // pkexec prompts after the helper starts, so allow time to type a password.
    final timeout = Duration(seconds: Platform.isLinux ? 120 : 30);
    // The TUN has its routes once this port answers (XrayConfigBuilder.tunnel).
    if (!await LocalPorts.waitFor(http, instance, timeout: timeout)) {
      final tail = instance.logTail;
      await instance.stop();
      await store.saveRecovery(replaces?.recovery);
      throw VpnException(tail.isEmpty ? 'Tunnel mode did not start' : 'Xray: $tail');
    }
    _adopt(_DesktopConnection(
      instance: instance,
      mode: VpnMode.tunnel,
      config: config,
      httpPort: http,
      sharePort: sharePort,
      slot: slot,
      tunnelInterface: interface,
      recovery: started.recovery,
      profiles: candidates,
    ));
    if (replaces != null) await _retire(replaces);
    return EngineSession(
      systemProxy: false,
      sharePort: sharePort,
      note: Platform.isLinux && !resolved
          ? 'System DNS isn\'t sent through the tunnel here (it needs systemd-resolved), so name lookups '
              'may go to your network\'s DNS server.'
          : null,
    );
  }

  XrayRunner? get _addressTester => _testCores != null ? _testCores.tester : testRunner;

  /// Which of their addresses the servers of [profiles] answer at, fastest
  /// first, by name (or by address, for a server given by that). One that
  /// takes connections isn't enough: behind some names is a machine that lets
  /// a client connect, and even opens the WebSocket, but passes nothing on, so
  /// each is tested with a request through the server. [hosts]: the addresses
  /// of each name. Servers that don't answer anywhere aren't in the result, nor
  /// are WireGuard ones, whose name stands for one address anyway.
  ///
  /// Takes about as long as the request does, plus [grace] for the other
  /// addresses, or [timeout] when a server doesn't answer at all.
  static Future<Map<String, List<String>>> answeringAddresses(
    List<V2rayProfile> profiles,
    Map<String, List<String>> hosts, {
    required XrayRunner? runner,
    String? bindInterface,
    Duration timeout = const Duration(seconds: 5),
    Duration grace = const Duration(seconds: 1),
    String url = DelayTester.defaultUrl,
  }) async {
    if (runner == null) return const {};
    // One config for each name is enough: it's the address that is tested.
    final servers = <String, V2rayProfile>{
      for (final p in profiles)
        if (p.isUsable && p.protocol != V2rayProtocol.wireguard) p.address: p,
    };
    List<String> of(String server) => hosts[server] ?? [server];
    final found = {for (final s in servers.keys) s: <String, int>{}};
    final enough = Completer<void>();
    final testers = <DelayTester>[];
    final tests = <Future<void>>[];
    try {
      // A core for each round, as one name has one set of addresses in it.
      final rounds = [
        for (var i = 0; i < 6; i++)
          [for (final s in servers.entries) if (i < of(s.key).length) s]
      ].where((r) => r.isNotEmpty).toList();
      final ports = await LocalPorts.free(rounds.fold(0, (n, r) => n + r.length));
      for (final (i, round) in rounds.indexed) {
        final tester = DelayTester(
          runner: runner,
          bindInterface: bindInterface,
          hosts: {for (final s in round) if (hosts.containsKey(s.key)) s.key: [of(s.key)[i]]},
          ports: [for (final _ in round) ports.removeLast()],
          timeout: timeout,
          batchSize: round.length,
          url: url,
        );
        testers.add(tester);
        tests.add(tester.run([for (final s in round) s.value], (id, result) {
          final ms = result.ms;
          if (ms == null) return;
          final server = round.firstWhere((s) => s.value.id == id).key;
          found[server]![of(server)[i]] = ms;
          if (found.values.every((a) => a.isNotEmpty)) {
            Timer(grace, () {
              if (!enough.isCompleted) enough.complete();
            });
          }
        }));
      }
      await Future.any([Future.wait(tests), enough.future]);
    } catch (e) {
      debugPrint('V2Ray: testing the servers\' addresses failed: $e');
    }
    for (final t in testers) {
      t.cancel();
    }
    for (final t in tests) {
      unawaited(t.catchError((_) {}));
    }
    return {
      for (final MapEntry(key: server, value: delays) in found.entries)
        if (delays.isNotEmpty) server: delays.keys.toList()..sort((a, b) => delays[a]!.compareTo(delays[b]!)),
    };
  }

  /// In a tunnel, whose server's address is fixed when it starts. In the other
  /// modes Xray looks it up for each connection.
  @override
  Future<bool> reconnectHelps() async {
    final live = _live;
    if (live == null || live.mode != VpnMode.tunnel || live.instance.hasExited) return false;
    try {
      final pinned = await pinServerAddresses(live.profiles);
      final answering = await answeringAddresses(pinned.profiles, pinned.hosts,
          runner: _addressTester, bindInterface: live.tunnelInterface);
      return answering.isNotEmpty && identical(_live, live);
    } on VpnException {
      return false;
    }
  }

  /// Each server name's addresses from its last lookup that worked.
  static final _knownAddresses = <String, List<String>>{};

  @visibleForTesting
  static void forgetKnownAddresses() => _knownAddresses.clear();

  static bool _isName(String address) => ShareLinkParser.parseIpv4(address) == null && !address.contains(':');

  @override
  Future<void> lookUpAhead(List<V2rayProfile> profiles) async {
    if (_live?.mode == VpnMode.tunnel) await rememberAddresses(profiles);
  }

  /// Looks up the servers of [profiles] whose addresses aren't known yet, a
  /// few at a time, for [pinServerAddresses] to fall back on.
  static Future<void> rememberAddresses(List<V2rayProfile> profiles,
      {Future<List<InternetAddress>> Function(String host) lookup = InternetAddress.lookup}) async {
    final names = {
      for (final p in profiles)
        if (_isName(p.address) && !_knownAddresses.containsKey(p.address)) p.address,
    }.take(300).toList();
    for (var i = 0; i < names.length; i += 8) {
      await Future.wait(names.skip(i).take(8).map((name) async {
        try {
          final found = await lookup(name).timeout(const Duration(seconds: 8));
          if (found.isNotEmpty) _knownAddresses[name] = [for (final a in found) a.address];
        } catch (_) {}
      }));
    }
  }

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
        if (_isName(p.address)) p.address,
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
      if (!_isName(p.address) || hosts.containsKey(p.address)) kept.add(p);
    }
    if (kept.isEmpty) {
      final name = profiles.first.address;
      throw VpnException(profiles.length == 1
          ? 'Couldn\'t look up the server address $name. Check your internet connection.'
          : 'Couldn\'t look up any of the servers\' addresses. Check your internet connection.');
    }
    return (profiles: kept, hosts: hosts);
  }

  /// What a core without a TUN needs of [pinServerAddresses]: the addresses
  /// of the WireGuard servers given by name. Xray looks other servers' names
  /// up with the system's DNS, but a WireGuard server's through the VPN. So
  /// alone, it never connects; in Auto, only while another server works,
  /// which is what's left for a name that isn't found here.
  @visibleForTesting
  static Future<Map<String, List<String>>> wireGuardAddresses(List<V2rayProfile> profiles,
      {Future<List<InternetAddress>> Function(String host) lookup = InternetAddress.lookup}) async {
    final named = [
      for (final p in profiles)
        if (p.protocol == V2rayProtocol.wireguard && _isName(p.address)) p
    ];
    if (named.isEmpty) return const {};
    try {
      return (await pinServerAddresses(named, lookup: lookup)).hosts;
    } on VpnException {
      if (named.length == profiles.length) rethrow;
      return const {};
    }
  }

  @override
  Future<bool> probe() async {
    final live = _live;
    if (live == null || live.instance.hasExited) return false;
    return probeThroughProxy('127.0.0.1:${live.httpPort}');
  }

  @override
  String? get activeOutboundTag => _live?.instance.lastOutboundTag;

  static Future<bool> _linuxResolvedActive() async {
    try {
      final active = await Process.run('systemctl', ['is-active', 'systemd-resolved']);
      final tool = await Process.run('which', ['resolvectl']);
      return active.stdout.toString().trim() == 'active' && tool.exitCode == 0;
    } catch (_) {
      return false;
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
    if (_stopping || _changing || !identical(_live?.instance, instance)) return;
    _live = null;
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
    final live = _live;
    _live = null;
    try {
      await _restoreProxy();
      await live?.instance.stop();
    } finally {
      _stopping = false;
      await store.saveRecovery(null);
    }
  }

  @override
  Future<void> recover() async {
    final record = await store.loadRecovery();
    if (record == null) return;
    await _undo(record);
    // It went down while one connection replaced another.
    final previous = record['previous'];
    if (previous is Map) await _undo(previous.cast<String, dynamic>());
    await store.saveRecovery(null);
  }

  Future<void> _undo(Map<String, dynamic> record) async {
    // The helpers stop the core by themselves once IRNet is gone; make sure.
    if (record['macHelper'] == true && MacTunnelHelper.isInstalled) {
      for (final slot in TunnelSlot.values) {
        try {
          await MacTunnelHelper().stopCore(slot);
        } catch (_) {}
      }
    }
    if (record['windowsTask'] == true) {
      for (final slot in TunnelSlot.values) {
        await WindowsTunnelTask().stopCore(slot);
      }
      await WindowsTunnelTask().clearStaleDns();
    }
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
  AndroidVpnEngine(this.store, {@visibleForTesting FlutterV2ray? plugin}) : _plugin = plugin;
  final V2rayStore store;

  final _events = StreamController<EngineEvent>.broadcast();
  FlutterV2ray? _plugin;
  _AndroidStart? _starting;
  bool _running = false;
  bool _initialized = false;

  /// The running VPN is Android's VPN (Tunnel mode), not just the local proxy.
  bool _tunnel = false;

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
        session: e['session'] as String?,
        refused: e['refused'] as String?,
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
  /// [session] is the start the report is about, and [refused] the one the
  /// running VPN couldn't change to. [joining]: it runs, but isn't on the
  /// hotspot a shared VPN comes over yet, so nothing gets through.
  /// [stopError]: it stopped for good, and why (that hotspot is gone:
  /// flutter_v2ray patch 6).
  void _onStatus(V2RayStatus status,
      {bool revoked = false, String? session, String? refused, bool joining = false, String? stopError}) {
    final connected = status.state == 'CONNECTED';
    if (connected && joining) return; // still connecting
    final starting = _starting;
    if (connected) {
      _reports++;
      _watchSilence();
      if (starting != null) {
        // The VPN being changed keeps reporting until the new config runs:
        // only its own session says that it does.
        if (session == starting.session || (session == null && !starting.replace)) {
          starting.end(_StartResult.connected);
        } else if (refused == starting.session) {
          starting.end(_StartResult.refused);
        }
      }
      if (!_running && starting == null) unawaited(_resume(session));
      _events.add(EngineTraffic(
        uploadSpeed: status.uploadSpeed,
        downloadSpeed: status.downloadSpeed,
        uploaded: status.upload,
        downloaded: status.download,
      ));
    } else if (status.state == 'DISCONNECTED' && starting != null && starting.replace) {
      // The VPN that was to change is gone. Also when a share's hotspot
      // went away (stopError): that was the old config's, as a change never
      // goes to one (see [_connect]), so the new one starts afresh.
      starting.end(revoked ? _StartResult.revoked : _StartResult.gone);
    } else if (status.state == 'DISCONNECTED' && starting != null && stopError != null) {
      // Gave up while connecting: the connect fails with why.
      starting.end(_StartResult.failed, error: stopError);
    } else if (status.state == 'DISCONNECTED' && _running && starting == null) {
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

  /// How long a running VPN may take to change: its core stops and starts,
  /// and starts again with the old config if the new one doesn't run.
  @visibleForTesting
  static Duration replaceTimeout = const Duration(seconds: 30);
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
    final starting = _starting;
    if (!_running || (starting != null && !starting.replace)) return;
    final reports = _reports;
    Map<String, Object?>? process;
    try {
      process = await _native.invokeMapMethod<String, Object?>(
          'vpnProcess', {'since': _since?.millisecondsSinceEpoch});
    } catch (_) {
      process = null;
    }
    // It reported meanwhile (which watches again), or IRNet stopped it.
    if (!_running || !identical(_starting, starting) || _reports != reports) return;
    if (process?['state'] != 'killed') {
      // Running, or it stopped the VPN itself first, and its own report of
      // why (another VPN app took over, say) is still on its way.
      _watchSilence();
      return;
    }
    if (starting != null) {
      starting.end(_StartResult.gone);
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
  Future<void> _resume(String? session) async {
    var record = await store.loadRecovery();
    // IRNet went away while the VPN was changing: the change went through
    // when the VPN reports its session.
    final next = record?['next'];
    if (next is Map && session != null && next['session'] == session) record = next.cast<String, dynamic>();
    final id = record?['profileId'] as String?;
    final proxy = record?['httpProxy'] as String?;
    if (id == null || proxy == null || _running) return;
    final udp = record?['udpProxy'] as String?;
    _running = true;
    _tunnel = udp != null && udp.isNotEmpty;
    _since = DateTime.now();
    _events.add(EngineResumed(
        id, EngineSession(httpProxy: proxy, udpProxy: udp == null || udp.isEmpty ? null : udp, systemProxy: true)));
  }

  /// The VPN service follows network changes, and looks the server up again.
  @override
  Future<bool> reconnectHelps() async => false;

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
  Future<void> lookUpAhead(List<V2rayProfile> profiles) async {
    // Elsewhere IRNet and the core are outside the VPN, and so are lookups.
    if (_running && _xrayTun) await DesktopVpnEngine.rememberAddresses(profiles);
  }

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    try {
      return await _connect(profiles, options);
    } catch (e) {
      // Whatever it was, it happened before the running VPN was touched.
      if (_running && e is! VpnChangeFailed) throw VpnChangeFailed(e is VpnException ? e.message : '$e');
      rethrow;
    }
  }

  Future<EngineSession> _connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    final profile = profiles.first;
    final bypassLan = options.bypassLan;
    final rules = options.rules;
    final plugin = await _ensurePlugin();
    final tunnel = options.mode == VpnMode.tunnel;
    if (tunnel && !await plugin.requestPermission()) {
      throw const VpnException('Android\'s VPN permission was not granted');
    }
    // A share over the sharing device's hotspot, which the VPN has to join
    // first (up to a minute, and Android may ask).
    final shared = profile.share;
    final hotspot = shared != null && shared.wifi != null;
    // Samsung keeps cloned apps out of a VPN with any app list, so with
    // clones Xray reads the VPN itself and the app lists move into it.
    final xrayTun = tunnel && await _clonedApps();
    // It can take seconds, or fail: before the running VPN is touched.
    final wireGuardHosts = xrayTun
        ? const <String, List<String>>{}
        : await DesktopVpnEngine.wireGuardAddresses(profiles);
    // Tunnel to Tunnel, the running VPN takes the new config over without
    // going down. Any other change involves Proxy mode, where Android has no
    // VPN to keep up. A change to a share over a hotspot stops and starts
    // too: it may not join in the time a change has, and the relay that
    // joins was tried that way only.
    if (_running && !(tunnel && _tunnel && !hotspot)) await disconnect();

    final socks = await LocalPorts.pick(10808);
    final http = await LocalPorts.pick(10809, avoid: {socks});
    final random = Random.secure();
    final pass = List.generate(16, (_) => random.nextInt(16).toRadixString(16)).join();
    final share = options.shareEntry;
    final Map<String, dynamic> config;
    if (xrayTun) {
      final pinned = await DesktopVpnEngine.pinServerAddresses(profiles);
      final hosts = {
        ...pinned.hosts,
        if (pinned.hosts.values.any((a) => a.length > 1))
          ...await DesktopVpnEngine.answeringAddresses(pinned.profiles, pinned.hosts,
              runner: testRunner, bindInterface: await currentTestInterface()),
      };
      config = XrayConfigBuilder.androidTunnel(pinned.profiles.first,
          socksPort: socks,
          httpPort: http,
          bypassLan: bypassLan,
          rules: rules,
          httpAuth: (user: 'irnet', pass: pass),
          hosts: hosts,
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
          shareEntry: share,
          wireGuardHosts: wireGuardHosts);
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
    if (shared != null && shared.wifi != null) {
      ShareConfig.markHotspotRelay(config, hostId: shared.hostId, wifi: shared.wifi!);
    }

    final httpProxy = 'irnet:$pass@127.0.0.1:$http';
    // The apps' UDP reaches Xray's SOCKS inbound through tun2socks; IRNet's
    // UDP probes go the same way (Tunnel mode only: in Proxy mode the apps'
    // UDP doesn't use the VPN at all).
    final udpProxy = tunnel ? '127.0.0.1:$socks' : null;

    /// [starting] is [_starting] already, so that [cancelConnect] finds it
    /// from the first moment.
    Future<_StartResult> start(_AndroidStart starting) async {
      final replace = starting.replace;
      final record = {
        'profileId': profile.id,
        'httpProxy': httpProxy,
        'udpProxy': udpProxy,
        'session': starting.session,
      };
      final previous = replace ? await store.loadRecovery() : null;
      if (previous != null) await store.saveRecovery({...previous, 'next': record});
      if (!replace) _since = DateTime.now();
      try {
        await plugin.startV2Ray(
          remark: profiles.length > 1 ? 'Auto (${profiles.length} servers)' : profile.name,
          config: XrayConfigBuilder.encode(config),
          bypassSubnets: tunnel ? routes : null,
          blockedApps: blockedApps,
          allowedApps: allowedApps,
          // Proxy mode: only the local proxy runs; apps use it if set to.
          proxyOnly: !tunnel,
          session: starting.session,
          replace: replace,
          notificationDisconnectButtonName: 'Disconnect',
        );
        // Joining the sharing device's hotspot gets a minute (ShareWifiRelay
        // gives up before this, and says why): Android may have to look for
        // it or ask the user.
        final result = await starting.result.timeout(
            replace ? replaceTimeout : Duration(seconds: hotspot ? 70 : 20),
            onTimeout: () => _StartResult.timedOut);
        if (result == _StartResult.connected) {
          await store.saveRecovery(record);
        } else if (previous != null) {
          await store.saveRecovery(previous);
        }
        return result;
      } finally {
        _starting = null;
      }
    }

    var result = _running
        ? await start(_starting = _AndroidStart('${DateTime.now().microsecondsSinceEpoch}', replace: true))
        : null;
    switch (result) {
      case _StartResult.refused:
      // Neither comes from a change (see [_onStatus] and [cancelConnect]).
      case _StartResult.failed:
      case _StartResult.cancelled:
        throw const VpnChangeFailed('The VPN core didn\'t start with it.');
      case _StartResult.revoked:
        _running = false;
        _silence?.cancel();
        await store.saveRecovery(null);
        throw const VpnRevoked('Android turned the VPN off: another VPN app took over, or it was turned off in the '
            'system settings.');
      case _StartResult.gone:
        // It had stopped by itself, so there was nothing to keep up.
        _running = false;
        result = null;
      case _StartResult.timedOut:
        // The VPN's process hangs: only a restart helps.
        await disconnect();
        result = null;
      case _StartResult.connected:
      case null:
    }
    String? error;
    if (result == null) {
      final starting = _starting = _AndroidStart('${DateTime.now().microsecondsSinceEpoch}', replace: false);
      result = await start(starting);
      error = starting.error;
    }
    if (result != _StartResult.connected) {
      _silence?.cancel();
      await store.saveRecovery(null);
      await plugin.stopV2Ray();
      // A shared VPN's hotspot can't be joined: a reconnect can't fix that.
      if (result == _StartResult.failed && error != null) throw VpnException(error, lasting: true);
      if (result == _StartResult.cancelled) throw const VpnCancelled();
      throw const VpnException('The VPN didn\'t come up. The server may be unreachable or the config wrong.');
    }
    _running = true;
    _tunnel = tunnel;
    _watchSilence();
    _xrayTun = xrayTun;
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
  Future<void> prepare(VpnMode mode) async {}

  @override
  void cancelConnect() {
    // Not a change of the running VPN: that takes seconds, and ends with the
    // VPN as it was or with the new config, never off.
    final starting = _starting;
    if (starting != null && !starting.replace) starting.end(_StartResult.cancelled);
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

enum _StartResult {
  connected,
  refused,
  gone,
  revoked,
  timedOut,

  /// It stopped for good while starting, and says why ([_AndroidStart.error]).
  failed,

  /// [AndroidVpnEngine.cancelConnect].
  cancelled,
}

/// A start (or a running VPN's change) AndroidVpnEngine waits for.
class _AndroidStart {
  _AndroidStart(this.session, {required this.replace});

  /// Names it in the VPN service's reports.
  final String session;

  /// It changes the VPN that is running.
  final bool replace;

  final _result = Completer<_StartResult>();
  Future<_StartResult> get result => _result.future;

  /// Why it [_StartResult.failed].
  String? error;

  void end(_StartResult result, {String? error}) {
    if (_result.isCompleted) return;
    this.error = error;
    _result.complete(result);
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
