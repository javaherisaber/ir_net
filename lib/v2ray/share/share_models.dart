/// VPN sharing: one IRNet shares its VPN with other devices over a hotspot
/// or the same Wi-Fi, through a WireGuard server inside Xray. No root needed
/// on either device: the other device sends its traffic *to* IRNet, which
/// carries it out like its own.
library;

import 'wg_keys.dart';

/// Fixed numbers of the share network.
class ShareNet {
  ShareNet._();

  /// Tunnel addresses: the sharing device would be .1, devices .2–.254.
  static const subnetPrefix = '10.250.77.';

  /// From here up, systems give ports to apps' outgoing connections (Linux
  /// and Android from 32768, the others from 49152). Any of those can be
  /// holding a port sharing wants to listen on, so its own are below.
  static const outgoingPorts = 32768;

  /// The WireGuard server (UDP); another is picked if it's taken.
  static const defaultPort = 17820;

  /// TCP, open only while a pairing code is on screen.
  static const pairPort = 17830;

  /// UDP: "where is the device sharing VPN X?" on the local network.
  static const discoveryPort = 17831;

  static const mtu = 1420;
  static const keepAlive = 25;

  /// What connected devices resolve names with (through the share).
  static const dns = ['1.1.1.1', '8.8.8.8'];

  /// Never reachable through the share: the sharing device's own networks
  /// (LAN, carrier NAT, loopback, link-local) and multicast.
  static const blockedCidrs = [
    '10.0.0.0/8',
    '172.16.0.0/12',
    '192.168.0.0/16',
    '100.64.0.0/10',
    '127.0.0.0/8',
    '169.254.0.0/16',
    '224.0.0.0/4',
    '255.255.255.255/32',
    '::1/128',
    'fc00::/7',
    'fe80::/10',
    'ff00::/8',
  ];

  /// Valid pairing codes: 6 digits.
  static bool isCode(String s) => RegExp(r'^\d{6}$').hasMatch(s);
}

/// What shared devices' traffic goes out through.
enum ShareRoute {
  /// IRNet's own VPN; while it's off, shared devices get nothing.
  irnet,

  /// IRNet's VPN while it's on; otherwise this device's connection as it
  /// is: another VPN app's tunnel if one is on, or the plain line.
  device,
}

/// The loopback SOCKS entry IRNet's VPN core opens for the share core
/// (see ShareConfig.entryInbound): fixed once sharing is set up, so a VPN
/// started without the app (Quick Settings tile, Always-on) has it too.
typedef ShareEntry = ({int port, String user, String pass});

/// A device allowed to use the share.
class SharedDevice {
  const SharedDevice({required this.name, required this.publicKey, required this.address, required this.addedAt});

  final String name;

  /// Its WireGuard public key (the private key never leaves it, except for
  /// a QR code made here for the WireGuard app).
  final String publicKey;

  /// Its tunnel address, e.g. "10.250.77.2".
  final String address;

  /// Unix milliseconds.
  final int addedAt;

  Map<String, dynamic> toJson() => {'name': name, 'pub': publicKey, 'addr': address, 'at': addedAt};

  static SharedDevice? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'], pub = json['pub'], addr = json['addr'];
    if (name is! String || pub is! String || addr is! String) return null;
    return SharedDevice(name: name, publicKey: pub, address: addr, addedAt: (json['at'] as num?)?.toInt() ?? 0);
  }
}

/// The sharing side's settings: its WireGuard identity and paired devices.
class ShareSettings {
  ShareSettings({
    this.enabled = false,
    this.route = ShareRoute.irnet,
    required this.privateKey,
    this.port = ShareNet.defaultPort,
    this.devices = const [],
    this.entry,
  });

  final bool enabled;
  final ShareRoute route;

  /// This device's WireGuard private key; its public key identifies the share.
  final String privateKey;
  final int port;
  final List<SharedDevice> devices;

  /// Made when sharing is first turned on; from then on every VPN config
  /// has it, so turning sharing on and off doesn't restart the VPN.
  final ShareEntry? entry;

  late final String publicKey = WgKeys.publicKeyOf(privateKey);

  static ShareSettings fresh() => ShareSettings(privateKey: WgKeys.generate().privateKey);

  /// The first tunnel address no device has, or null when all are taken.
  String? nextAddress() {
    final used = devices.map((d) => d.address).toSet();
    for (var i = 2; i < 255; i++) {
      final a = '${ShareNet.subnetPrefix}$i';
      if (!used.contains(a)) return a;
    }
    return null;
  }

  ShareSettings copyWith({
    bool? enabled,
    ShareRoute? route,
    int? port,
    List<SharedDevice>? devices,
    ShareEntry? entry,
  }) =>
      ShareSettings(
        enabled: enabled ?? this.enabled,
        route: route ?? this.route,
        privateKey: privateKey,
        port: port ?? this.port,
        devices: devices ?? this.devices,
        entry: entry ?? this.entry,
      );

  /// What the share core runs with.
  ShareServerSpec get spec => ShareServerSpec(privateKey: privateKey, port: port, peers: devices);

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'route': route.name,
        'key': privateKey,
        'port': port,
        'devices': [for (final d in devices) d.toJson()],
        if (entry case final e?) 'entry': {'port': e.port, 'user': e.user, 'pass': e.pass},
      };

  static ShareEntry? _entryFrom(Object? j) {
    if (j is! Map) return null;
    final port = j['port'], user = j['user'], pass = j['pass'];
    if (port is! int || port <= 0 || port > 65535 || user is! String || pass is! String) return null;
    if (user.isEmpty || pass.isEmpty) return null;
    return (port: port, user: user, pass: pass);
  }

  static ShareSettings? fromJson(Object? json) {
    if (json is! Map || json['key'] is! String) return null;
    try {
      final s = ShareSettings(
        enabled: json['enabled'] == true,
        route: ShareRoute.values.where((r) => r.name == json['route']).firstOrNull ?? ShareRoute.irnet,
        privateKey: json['key'] as String,
        port: (json['port'] as num?)?.toInt() ?? ShareNet.defaultPort,
        devices: (json['devices'] as List? ?? const []).map(SharedDevice.fromJson).whereType<SharedDevice>().toList(),
        entry: _entryFrom(json['entry']),
      );
      s.publicKey; // throws on a damaged key
      return s;
    } catch (_) {
      return null;
    }
  }
}

/// What a connect needs to run the WireGuard server: this device's key, the
/// port, and who may connect.
class ShareServerSpec {
  const ShareServerSpec({required this.privateKey, required this.port, required this.peers});
  final String privateKey;
  final int port;
  final List<SharedDevice> peers;
}

/// The hotspot IRNet turns on on the sharing device (Android's local-only
/// hotspot): what another device needs to join it. Android picks the name
/// and password, new each time the hotspot starts.
class ShareWifi {
  const ShareWifi({required this.ssid, this.pass = '', this.security = 'wpa2'});

  final String ssid;
  final String pass;

  /// "wpa2" (also WPA3 transition, which WPA2 devices join), "wpa3" or "open".
  final String security;

  static const securities = {'wpa2', 'wpa3', 'open'};

  /// A Wi-Fi name and password as Android and phones' cameras take them,
  /// or null when they couldn't be one.
  static ShareWifi? from(String? ssid, String? pass, String? security) {
    final name = ssid ?? '';
    final key = pass ?? '';
    final kind = securities.contains(security) ? security! : 'wpa2';
    if (name.isEmpty || name.length > 32 || key.length > 63) return null;
    if (kind != 'open' && key.length < 8) return null;
    return ShareWifi(ssid: name, pass: kind == 'open' ? '' : key, security: kind);
  }

  /// The standard Wi-Fi QR code: a phone's camera offers to join it.
  String toQr() {
    String esc(String s) => s.replaceAllMapped(RegExp(r'[\\;,:"]'), (m) => '\\${m[0]}');
    final type = switch (security) { 'open' => 'nopass', 'wpa3' => 'SAE', _ => 'WPA' };
    return 'WIFI:T:$type;S:${esc(ssid)};${security == 'open' ? '' : 'P:${esc(pass)};'};';
  }

  @override
  bool operator ==(Object other) =>
      other is ShareWifi && other.ssid == ssid && other.pass == pass && other.security == security;

  @override
  int get hashCode => Object.hash(ssid, pass, security);
}

/// What the QR code beside a pairing code carries: the code, where the
/// sharing device listens for it, and the hotspot it turned on, so a device
/// that scans it joins that hotspot and pairs without looking for the
/// sharing device or typing anything.
class ShareInvite {
  const ShareInvite({
    required this.code,
    required this.hostId,
    this.hostName = '',
    this.addresses = const [],
    this.port = ShareNet.pairPort,
    this.wifi,
  });

  final String code;

  /// The share's id (the sharing device's WireGuard public key): pairing
  /// checks that it reached that device.
  final String hostId;

  /// The sharing device's name, to show while pairing.
  final String hostName;

  /// The sharing device's local IPv4 addresses, its hotspot's first.
  final List<String> addresses;

  /// Where it listens for pairing.
  final int port;

  /// IRNet's own hotspot on the sharing device, while it's on.
  final ShareWifi? wifi;

  static const _scheme = 'irnet';
  static const _host = 'share';

  String toUri() => Uri(scheme: _scheme, host: _host, queryParameters: {
        'c': code,
        'id': hostId,
        if (hostName.isNotEmpty) 'n': hostName,
        if (addresses.isNotEmpty) 'a': addresses.join(','),
        if (port != ShareNet.pairPort) 'p': '$port',
        if (wifi case final w?) ...{
          'w': w.ssid,
          if (w.pass.isNotEmpty) 'wp': w.pass,
          if (w.security != 'wpa2') 'ws': w.security,
        },
      }).toString();

  /// The invite in a scanned QR code, or null for anything else.
  static ShareInvite? parse(String text) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.scheme != _scheme || uri.host != _host) return null;
    final q = uri.queryParameters;
    final code = q['c'] ?? '';
    final id = q['id'] ?? '';
    final port = int.tryParse(q['p'] ?? '') ?? ShareNet.pairPort;
    if (!ShareNet.isCode(code) || !WgKeys.isKey(id) || port <= 0 || port > 65535) return null;
    return ShareInvite(
      code: code,
      hostId: id,
      hostName: _clip((q['n'] ?? '').trim(), 48),
      addresses: (q['a'] ?? '').split(',').map((a) => a.trim()).where(_isIPv4).toList(),
      port: port,
      wifi: q['w'] == null ? null : ShareWifi.from(q['w'], q['wp'], q['ws'] ?? 'wpa2'),
    );
  }

  static String _clip(String s, int max) => s.length <= max ? s : '${s.substring(0, max - 1)}…';

  static bool _isIPv4(String s) {
    final parts = s.split('.');
    return parts.length == 4 && parts.every((p) => RegExp(r'^\d{1,3}$').hasMatch(p) && int.parse(p) <= 255);
  }
}

/// A config that came from another device's share (kept in its
/// wireguard:// link as `irnetshare=<host public key>`).
class ShareTarget {
  const ShareTarget({required this.hostId, this.hotspot = false, this.wifi});

  /// The sharing device's WireGuard public key.
  final String hostId;

  /// Paired over that device's hotspot, where it's always the router: its
  /// address is looked up again at each connect.
  final bool hotspot;

  /// Paired over the hotspot IRNet turned on there: on Android the VPN
  /// joins it, and reaches the sharing device over it only.
  final ShareWifi? wifi;
}
