import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../utils/physical_link.dart';
import '../models.dart';
import '../v2ray_store.dart';
import '../xray_config.dart';
import '../xray_runner.dart';
import 'share_config.dart';
import 'share_host.dart';
import 'share_models.dart';
import 'share_pairing.dart';
import 'wg_keys.dart';

/// One of this device's addresses other devices can reach it at.
@immutable
class ShareAddress {
  const ShareAddress({required this.address, required this.interface, required this.label, this.hotspot = false});
  final String address;
  final String interface;

  /// "Hotspot", "Wi-Fi", or the interface's name.
  final String label;

  /// This device's own hotspot (or Internet Sharing), where it's the router.
  final bool hotspot;
}

/// A QR code's config for the WireGuard app (iPhone, or a device without
/// IRNet): made here with a key pair of its own, for one endpoint.
class ShareQr {
  const ShareQr({required this.conf, required this.endpoint, required this.device});
  final String conf;
  final String endpoint;
  final SharedDevice device;
}

/// VPN sharing for the UI: this device's share (on or off, the route,
/// paired devices, pairing codes, QR configs) and joining another device's
/// share with its code.
class ShareController extends ChangeNotifier {
  ShareController({
    required V2rayStore store,
    required this.vpnConnected,
    required this.reconnectVpn,
    this.entryPort,
    ShareHost? host,
    bool useDefaultHost = true,
    PhysicalLinkReader? links,
    ShareFinder? finder,
    PairingClient? pairingClient,
    this.pairPort = ShareNet.pairPort,
  })  : _store = store,
        host = host ?? (useDefaultHost ? ShareHost.forPlatform() : null),
        _links = links,
        _finder = finder ?? const ShareFinder(),
        _client = pairingClient ?? const PairingClient();

  final V2rayStore _store;
  final ShareHost? host;
  final PhysicalLinkReader? _links;
  final ShareFinder _finder;
  final PairingClient _client;
  final int pairPort;

  /// Whether IRNet's VPN is connected now.
  final bool Function() vpnConnected;

  /// Gives a connected VPN the settings as they are now, so its config gains
  /// the share entry.
  final Future<void> Function() reconnectVpn;

  /// Where the connected VPN has the share entry, when not at its own port.
  final int? Function()? entryPort;

  ShareSettings? _settings;
  ShareHostStatus _status = const ShareHostStatus();
  String _hostName = '';
  bool _loaded = false;
  bool _busy = false;
  String? _error;
  StreamSubscription<ShareHostStatus>? _statusSub;
  bool _portRetried = false;

  /// This platform can share (Android, desktop with the bundled core).
  bool get supported => host != null;
  bool get loaded => _loaded;
  ShareSettings? get settings => _settings;
  bool get enabled => _settings?.enabled == true;
  ShareRoute get route => _settings?.route ?? ShareRoute.irnet;
  List<SharedDevice> get devices => _settings?.devices ?? const [];
  ShareHostStatus get status => _status;
  String get hostName => _hostName;

  /// Turning sharing on or off, or changing the route, is in progress.
  bool get busy => _busy;

  /// The last thing that went wrong, for the UI.
  String? get error => _error ?? _status.error;

  /// What every VPN config gets once sharing was set up (null before).
  ShareEntry? get entry => _settings?.entry;

  /// Reads the saved settings and resumes sharing; once, however often called.
  Future<void> load() => _loading ??= _load();
  Future<void>? _loading;

  Future<void> _load() async {
    final json = await _store.loadShare();
    _settings = ShareSettings.fromJson(json);
    _hostName = await (host?.deviceName() ?? Future.value(''));
    _loaded = true;
    final h = host;
    if (h != null) {
      _statusSub = h.statusChanges.listen(_onStatus);
      _status = await h.status();
      if (_status.stoppedByUser) {
        await _stoppedFromNotification();
      } else if (enabled) {
        // Back after a restart (or a reboot on Android): share again.
        unawaited(_apply().catchError((Object e) => debugPrint('Share: resume failed: $e')));
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _pairingTimer?.cancel();
    unawaited(_pairing?.close());
    super.dispose();
  }

  void _onStatus(ShareHostStatus s) {
    _status = s;
    if (s.stoppedByUser && enabled) {
      unawaited(_stoppedFromNotification());
      return;
    }
    final err = s.error;
    if (err != null && enabled && !_portRetried && _isPortInUse(err)) {
      _portRetried = true;
      unawaited(_movePort());
    }
    notifyListeners();
  }

  static bool _isPortInUse(String error) => RegExp(r'address already in use|bind', caseSensitive: false).hasMatch(error);

  Future<void> _stoppedFromNotification() async {
    final s = _settings;
    await _closePairing();
    if (s != null && s.enabled) {
      _settings = s.copyWith(enabled: false);
      await _save();
    }
    await host?.clearStoppedByUser();
    _status = const ShareHostStatus();
    notifyListeners();
  }

  /// Another app has the WireGuard port: move to a free one. Paired IRNet
  /// devices find the new one; QR configs need making again.
  Future<void> _movePort() async {
    final s = _settings;
    if (s == null) return;
    final port = await _freeUdpPort(avoid: {s.port});
    if (port == null) return;
    _settings = s.copyWith(port: port);
    await _save();
    try {
      await _apply();
    } catch (e) {
      debugPrint('Share: moving the port failed: $e');
    }
  }

  static Future<int?> _freeUdpPort({Set<int> avoid = const {}}) async {
    final random = Random();
    final candidates = [
      for (var p = ShareNet.defaultPort; p < ShareNet.defaultPort + 10; p++) p,
      for (var i = 0; i < 20; i++) 40000 + random.nextInt(20000),
    ];
    for (final port in candidates) {
      if (avoid.contains(port)) continue;
      try {
        final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
        s.close();
        return port;
      } catch (_) {}
    }
    return null;
  }

  Future<void> _save() async {
    final s = _settings;
    if (s != null) await _store.saveShare(s.toJson());
  }

  ShareSettings _ensureSettings() => _settings ??= ShareSettings.fresh();

  /// Turns sharing on or off.
  Future<void> setEnabled(bool on) async {
    if (host == null || _busy || on == enabled) return;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      var s = _ensureSettings();
      var needsReconnect = false;
      if (on) {
        if (s.entry == null) {
          s = s.copyWith(entry: await _newEntry());
          // The VPN running now has no entry yet.
          needsReconnect = vpnConnected();
        }
        if (_status.running == false && !await _udpFree(s.port)) {
          final port = await _freeUdpPort(avoid: {s.port});
          if (port != null) s = s.copyWith(port: port);
        }
      } else {
        await _closePairing();
      }
      _settings = s.copyWith(enabled: on);
      _portRetried = false;
      await _save();
      if (needsReconnect) await reconnectVpn();
      await _apply();
    } catch (e) {
      _error = e is ShareHostException ? e.message : '$e';
      if (on) {
        _settings = _settings?.copyWith(enabled: false);
        await _save();
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  static Future<bool> _udpFree(int port) async {
    try {
      final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
      s.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<ShareEntry> _newEntry() async {
    final random = Random.secure();
    final port = await LocalPorts.pick(20000 + random.nextInt(30000));
    final pass = List.generate(24, (_) => random.nextInt(16).toRadixString(16)).join();
    return (port: port, user: 'share', pass: pass);
  }

  Future<void> setRoute(ShareRoute route) async {
    final s = _ensureSettings();
    if (s.route == route) return;
    _settings = s.copyWith(route: route);
    await _save();
    notifyListeners();
    await _applyReporting();
  }

  /// IRNet's VPN connected or disconnected, or its entry moved: on desktop
  /// the share core switches here (Android's service follows the VPN itself).
  Future<void> onVpnChanged() async {
    if (!enabled || host == null || host!.followsVpn) return;
    await _applyReporting();
  }

  Future<void> _applyReporting() async {
    try {
      _error = null;
      await _apply();
    } catch (e) {
      _error = e is ShareHostException ? e.message : '$e';
    }
    notifyListeners();
  }

  /// Runs (or stops) the share core to match the settings.
  Future<void> _apply() async {
    final s = _settings;
    final h = host;
    if (s == null || h == null) return;
    if (!s.enabled) {
      await h.stop();
      return;
    }
    final own = s.entry;
    if (own == null) return;
    final entry = (port: entryPort?.call() ?? own.port, user: own.user, pass: own.pass);
    final cores = ShareConfig.cores(s.spec, route: s.route, entry: entry);
    final n = s.devices.length;
    final who = n == 1 ? '1 device' : '$n devices';
    final self = !kIsWeb && Platform.isAndroid ? 'phone' : 'computer';
    await h.run(ShareRunSpec(
      configOn: XrayConfigBuilder.encode(cores.vpnOn),
      configOff: XrayConfigBuilder.encode(cores.vpnOff),
      vpnOn: vpnConnected(),
      hostId: s.publicKey,
      hostName: _hostName,
      port: s.port,
      title: 'Sharing your VPN',
      textOn: n == 0 ? 'Add a device in IRNet to share with it' : '$who can use IRNet\'s VPN through this $self',
      textOff: n == 0
          ? 'Add a device in IRNet to share with it'
          : s.route == ShareRoute.irnet
              ? 'IRNet\'s VPN is off, so ${n == 1 ? 'your device is' : 'your $n devices are'} offline'
              : 'IRNet\'s VPN is off, so ${n == 1 ? 'your device uses' : 'your $n devices use'} this $self\'s '
                  'normal internet',
    ));
  }

  // ───────────────────────────── devices ─────────────────────────────

  /// Adds (or re-adds, for a key already paired) a device; returns it.
  Future<SharedDevice> _addDevice(String name, String publicKey) async {
    final s = _ensureSettings();
    final existing = s.devices.where((d) => d.publicKey == publicKey).firstOrNull;
    final address = existing?.address ?? s.nextAddress();
    if (address == null) throw const PairingException('This device already shares with as many devices as it can.');
    final device = SharedDevice(
      name: name,
      publicKey: publicKey,
      address: address,
      addedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _settings = s.copyWith(devices: [
      for (final d in s.devices)
        if (d.publicKey != publicKey) d,
      device,
    ]);
    await _save();
    notifyListeners();
    await _applyReporting();
    return device;
  }

  Future<void> removeDevice(String publicKey) async {
    final s = _settings;
    if (s == null) return;
    _settings = s.copyWith(devices: s.devices.where((d) => d.publicKey != publicKey).toList());
    await _save();
    notifyListeners();
    await _applyReporting();
  }

  // ───────────────────────────── pairing (sharing side) ─────────────────────────────

  PairingServer? _pairing;
  Timer? _pairingTimer;
  String? _lastPaired;

  /// How long a code stays on screen before pairing closes by itself.
  static const pairingWindow = Duration(minutes: 10);

  /// The code on screen, or null while no pairing is open.
  String? get code => _pairing?.code;

  /// The port pairing listens on ([pairPort], or the one picked for 0).
  int? get pairingPort => _pairing?.boundPort;

  /// What the QR code beside the code carries, reaching this device at
  /// [addresses]; null while no pairing is open.
  ShareInvite? invite(List<ShareAddress> addresses) {
    final server = _pairing;
    final s = _settings;
    if (server == null || s == null) return null;
    return ShareInvite(
      code: server.code,
      hostId: s.publicKey,
      hostName: _hostName,
      addresses: [for (final a in addresses) a.address],
      port: server.boundPort,
    );
  }

  /// The device that paired most recently while this code window was open.
  String? get lastPaired => _lastPaired;

  /// Opens pairing (sharing must be on): shows a code, listens for it, and
  /// lets discovery answer devices that don't know this share yet.
  Future<String> openPairing() async {
    final h = host;
    if (h == null || !enabled) throw const PairingException('Turn sharing on first.');
    final existing = _pairing;
    if (existing != null) return existing.code;
    _lastPaired = null;
    final server = PairingServer(
      port: pairPort,
      onPaired: (name, pub) async {
        final d = await _addDevice(name, pub);
        final s = _settings!;
        return PairingGrant(hostId: s.publicKey, hostName: _hostName, address: d.address, port: s.port);
      },
      onCodeChanged: (_) => notifyListeners(),
    );
    try {
      await server.open();
    } on SocketException catch (e) {
      throw PairingException('Couldn\'t listen for devices (${e.osError?.message ?? e.message}).');
    }
    server.paired.listen((name) {
      _lastPaired = name;
      notifyListeners();
    });
    _pairing = server;
    await h.setPairing(DateTime.now().add(pairingWindow));
    _pairingTimer?.cancel();
    _pairingTimer = Timer(pairingWindow, () => unawaited(closePairing()));
    notifyListeners();
    return server.code;
  }

  Future<void> closePairing() async {
    await _closePairing();
    notifyListeners();
  }

  Future<void> _closePairing() async {
    _pairingTimer?.cancel();
    _pairingTimer = null;
    final server = _pairing;
    _pairing = null;
    await server?.close();
    try {
      await host?.setPairing(null);
    } catch (_) {}
  }

  // ───────────────────────────── QR (WireGuard app) ─────────────────────────────

  /// This device's local addresses, its hotspot's first.
  Future<List<ShareAddress>> addresses() async {
    final out = <ShareAddress>[];
    try {
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in i.addresses) {
          if (!isPrivateIPv4(a.address)) continue;
          final name = i.name;
          final lower = name.toLowerCase();
          final hotspot = RegExp(r'^(ap\d|swlan|softap|wlan1|rndis|ncm|bt-pan|bridge1\d\d)').hasMatch(lower) ||
              lower.startsWith('local area connection*');
          final wifi = !hotspot && RegExp(r'^(wlan|wl|wi-?fi|en0$)').hasMatch(lower);
          if (lower.startsWith('tun') || lower.startsWith('utun') || lower.startsWith('wg')) continue;
          out.add(ShareAddress(
            address: a.address,
            interface: name,
            label: hotspot ? 'Hotspot' : (wifi ? 'Wi-Fi' : name),
            hotspot: hotspot,
          ));
        }
      }
    } catch (_) {}
    out.sort((a, b) => (b.hotspot ? 1 : 0).compareTo(a.hotspot ? 1 : 0));
    return out;
  }

  /// A config for the WireGuard app reaching this device at [endpoint]. The
  /// key pair is made here, so the device is paired once it's made.
  Future<ShareQr> makeQr({required String deviceName, required ShareAddress endpoint}) async {
    if (!enabled) throw const PairingException('Turn sharing on first.');
    final keys = WgKeys.generate();
    final device = await _addDevice(deviceName.trim().isEmpty ? 'WireGuard app' : deviceName.trim(), keys.publicKey);
    final s = _settings!;
    final conf = ShareConfig.clientConf(
      privateKey: keys.privateKey,
      hostId: s.publicKey,
      hostName: _hostName,
      address: device.address,
      endpointHost: endpoint.address,
      port: s.port,
      hotspot: endpoint.hotspot,
    );
    return ShareQr(conf: conf, endpoint: '${endpoint.address}:${s.port}', device: device);
  }

  // ───────────────────────────── joining a share ─────────────────────────────

  Future<InternetAddress?> _gateway() async {
    try {
      final link = await (_links ?? PhysicalLinkReader()).read().timeout(const Duration(seconds: 3));
      final g = link?.gateway;
      return g != null && isPrivateIPv4(g.address) ? g : null;
    } catch (_) {
      return null;
    }
  }

  /// Pairs with the device showing [code] (looked for on this hotspot or
  /// Wi-Fi, or at [address]) and returns the config to import. With an
  /// [invite] (its QR code) the code is the invite's, and it's tried at the
  /// addresses the invite carries first. Throws [PairingException] with a
  /// message for the user.
  Future<String> pair(String code, {String? address, ShareInvite? invite}) async {
    if (invite != null) code = invite.code;
    if (!ShareNet.isCode(code)) throw const PairingException('The code is 6 digits.');
    await load();
    // This device joins with its own sharing key, so pairing again with the
    // same device keeps its one entry (and address) there instead of adding
    // another.
    final mine = _ensureSettings();
    await _save();
    final keys = (privateKey: mine.privateKey, publicKey: mine.publicKey);
    final name = await (host?.deviceName() ?? Future.value('IRNet device'));
    final gateway = await _gateway();
    // The router first: on its hotspot the sharing device is the router.
    void routerFirst(List<InternetAddress> list) =>
        list.sort((a, b) => (b == gateway ? 1 : 0).compareTo(a == gateway ? 1 : 0));
    // Devices showing a code here; after a QR code, only the one it's from.
    Future<List<InternetAddress>> showingACode() async {
      final found = await _finder.find(hostId: invite?.hostId, targets: [if (gateway != null) gateway]);
      final showing = found.where((f) => f.pairing).map((f) => f.address).toList();
      routerFirst(showing);
      if (showing.isEmpty && gateway != null) showing.add(gateway);
      return showing;
    }

    final typed = address != null && address.trim().isNotEmpty;
    final fromInvite = !typed && invite != null && invite.addresses.isNotEmpty;
    final List<InternetAddress> targets;
    if (typed) {
      final parsed = InternetAddress.tryParse(address.trim());
      if (parsed == null) throw const PairingException('That isn\'t an IP address, e.g. 192.168.43.1.');
      targets = [parsed];
    } else if (fromInvite) {
      targets = invite.addresses.map(InternetAddress.tryParse).whereType<InternetAddress>().toList();
      routerFirst(targets);
    } else {
      targets = await showingACode();
    }
    if (targets.isEmpty) {
      throw const PairingException('No device showing a code was found. Check that both are on the same hotspot or '
          'Wi-Fi, or enter the sharing device\'s address.');
    }
    PairingException? last;
    final tried = <InternetAddress>{};
    Future<String?> tryEach(List<InternetAddress> list) async {
      for (final target in list) {
        if (tried.length >= 4 || !tried.add(target)) continue;
        try {
          final grant = await _client.pair(target, code, name: name, publicKey: keys.publicKey, port: invite?.port);
          if (invite != null && grant.hostId != invite.hostId) {
            throw const PairingException('That isn\'t the device whose QR code you scanned.');
          }
          final seen = await _store.loadShareSeen();
          await _store.saveShareSeen({...seen, grant.hostId: target.address});
          return ShareConfig.clientLink(
            privateKey: keys.privateKey,
            hostId: grant.hostId,
            hostName: grant.hostName,
            address: grant.address,
            endpointHost: target.address,
            port: grant.port,
            hotspot: gateway != null && target == gateway,
          );
        } on PairingException catch (e) {
          last = e;
          // A QR code's addresses are all that one device: once it has
          // answered no (the code changed, say), the others would too, and
          // each wrong try brings its code closer to changing.
          if (invite != null && !e.unreachable) return null;
        }
      }
      return null;
    }

    final link = await tryEach(targets) ??
        // None of the QR code's addresses answered (this device is on
        // another of the sharing device's networks, say): look for it.
        (fromInvite && last?.unreachable == true ? await tryEach(await showingACode()) : null);
    if (link != null) return link;
    throw last ?? const PairingException('Pairing failed.');
  }

  /// [p] pointed at where its sharing device is now, for a share's config:
  /// asked for by its id (on the router, at its last address, and by
  /// broadcast), else the router for one paired over a hotspot.
  Future<V2rayProfile> resolve(V2rayProfile p) async {
    final share = p.share;
    if (share == null) return p;
    final gateway = await _gateway();
    final seen = await _store.loadShareSeen();
    final targets = <InternetAddress>{
      if (gateway != null) gateway,
      if (InternetAddress.tryParse(seen[share.hostId] ?? '') case final a?) a,
      if (InternetAddress.tryParse(p.address) case final a?) a,
    };
    try {
      final found = await _finder.find(hostId: share.hostId, targets: targets.toList());
      if (found.isNotEmpty) {
        final f = found.first;
        if (seen[share.hostId] != f.address.address) {
          await _store.saveShareSeen({...seen, share.hostId: f.address.address});
        }
        return p.withAddress(f.address.address, port: f.port);
      }
    } catch (e) {
      debugPrint('Share: lookup failed: $e');
    }
    if (share.hotspot && gateway != null) return p.withAddress(gateway.address);
    final last = seen[share.hostId];
    return last == null ? p : p.withAddress(last);
  }
}
