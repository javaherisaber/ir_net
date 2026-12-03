import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'local_network.dart' show LocalNetworkReader;

typedef RunCommand = Future<ProcessResult> Function(String executable, List<String> arguments);

/// What carries the connection.
enum LinkKind { wifi, ethernet, mobile, other }

/// The Wi-Fi, Ethernet or mobile connection under any VPN: the interface the
/// direct-path checks are tied to, its address and its router.
@immutable
class PhysicalLink {
  const PhysicalLink({
    required this.interface,
    required this.address,
    this.index,
    this.gateway,
    this.kind = LinkKind.other,
    this.label,
    this.tunnelInPath = false,
    this.tunnelName,
    this.vpnService,
    this.validated,
    this.systemProxy,
  });

  /// Device name ("en0", "wlan0"); the adapter's name on Windows.
  final String interface;

  /// Interface index, for IP_BOUND_IF (macOS) and IP_UNICAST_IF (Windows).
  final int? index;

  /// Its IPv4 address.
  final InternetAddress address;

  /// The router (default gateway). Mobile data usually has none.
  final InternetAddress? gateway;
  final LinkKind kind;

  /// The system's name for it, e.g. "Wi-Fi", "Ethernet".
  final String? label;

  /// Internet traffic goes through a VPN tunnel (any app's) instead of this
  /// interface.
  final bool tunnelInPath;

  /// The interface (or Windows adapter) that tunnel uses: "utun4", "wg0".
  final String? tunnelName;

  /// macOS: the connected VPN service, by app and configuration ("V2Box",
  /// "WireGuard VS9").
  final String? vpnService;

  /// Android: the system found internet on this network itself.
  final bool? validated;

  /// macOS: a system proxy is set ("127.0.0.1:1087"). IRNet's checks don't
  /// follow it, so a VPN app running as a system proxy isn't in their path.
  final String? systemProxy;

  /// "Wi-Fi (en0)", "Ethernet", "Mobile data (rmnet0)".
  String get displayName {
    final name = label ?? switch (kind) {
      LinkKind.wifi => 'Wi-Fi',
      LinkKind.ethernet => 'Ethernet',
      LinkKind.mobile => 'Mobile data',
      LinkKind.other => null,
    };
    if (name == null || name == interface) return interface;
    return '$name ($interface)';
  }

  /// Same interface, address and router: sockets and samples still apply.
  bool sameRoute(PhysicalLink? other) =>
      other != null && other.interface == interface && other.address == address && other.gateway == gateway;

  @override
  bool operator ==(Object other) =>
      other is PhysicalLink &&
      sameRoute(other) &&
      other.index == index &&
      other.kind == kind &&
      other.label == label &&
      other.tunnelInPath == tunnelInPath &&
      other.tunnelName == tunnelName &&
      other.vpnService == vpnService &&
      other.validated == validated &&
      other.systemProxy == systemProxy;

  @override
  int get hashCode => Object.hash(interface, address, gateway, tunnelInPath, tunnelName);

  @override
  String toString() => 'PhysicalLink($displayName ${address.address} via ${gateway?.address}'
      '${tunnelInPath ? ', tunnel ${tunnelName ?? '?'}${vpnService == null ? '' : ' ($vpnService)'}' : ''})';
}

/// A public address whose route tells whether a VPN tunnel carries internet
/// traffic (any foreign address would do).
const routeProbeAddress = '1.1.1.1';

/// Tunnel-like interface names: VPNs, never Wi-Fi or Ethernet.
bool isTunnelInterface(String name) {
  final n = name.toLowerCase();
  return const ['utun', 'tun', 'tap', 'irnet', 'ipsec', 'ppp', 'wg', 'lo', 'gif', 'stf', 'zt', 'tailscale']
      .any(n.startsWith);
}

/// The kind of link from the system's port name (macOS "Wi-Fi", Windows
/// media type) or else the device name's prefix.
LinkKind linkKindOf(String device, [String? port]) {
  final p = port?.toLowerCase() ?? '';
  if (p.contains('wi-fi') || p.contains('wifi') || p.contains('802.11') || p.contains('wireless') || p.contains('wlan')) {
    return LinkKind.wifi;
  }
  if (p.contains('iphone') || p.contains('mobile') || p.contains('cellular') || p.contains('wwan')) {
    return LinkKind.mobile;
  }
  if (p.contains('ethernet') || p.contains('lan') || p.contains('thunderbolt') || p.contains('802.3')) {
    return LinkKind.ethernet;
  }
  final d = device.toLowerCase();
  if (const ['wlan', 'wlp', 'wl', 'swlan'].any(d.startsWith)) return LinkKind.wifi;
  if (const ['rmnet', 'ccmni', 'pdp', 'wwan', 'wwp', 'seth', 'v4-rmnet'].any(d.startsWith)) return LinkKind.mobile;
  if (const ['eth', 'enp', 'eno', 'ens', 'enx'].any(d.startsWith)) return LinkKind.ethernet;
  return LinkKind.other;
}

/// Finds the physical link and whether a VPN tunnel sits between it and the
/// internet: from the routing table on desktops (`netstat`/`route` on macOS,
/// `ip route` on Linux, PowerShell's NetRoute on Windows) and from
/// ConnectivityManager on Android.
class PhysicalLinkReader {
  PhysicalLinkReader({
    RunCommand? run,
    Future<List<NetworkInterface>> Function()? interfaces,
    MethodChannel? channel,
  })  : _run = run ?? Process.run,
        _interfaces = interfaces ?? (() => NetworkInterface.list(type: InternetAddressType.IPv4)),
        _channel = channel ?? pathChannel;

  final RunCommand _run;
  final Future<List<NetworkInterface>> Function() _interfaces;
  final MethodChannel _channel;

  /// Android's link details, router pings and TCP handshakes.
  static const pathChannel = MethodChannel('ir_net/path');

  /// macOS: device → hardware port ("en0" → "Wi-Fi").
  Map<String, String> _ports = const {};

  static bool get isSupported =>
      !kIsWeb && (Platform.isMacOS || Platform.isLinux || Platform.isWindows || Platform.isAndroid);

  Future<PhysicalLink?> read() async {
    if (!isSupported) return null;
    try {
      if (Platform.isMacOS) return await _macos();
      if (Platform.isLinux) return await _linux();
      if (Platform.isWindows) return await _windows();
      if (Platform.isAndroid) return await _android();
    } catch (e) {
      debugPrint('Path check: no physical link: $e');
    }
    return null;
  }

  Future<String> _out(String exe, List<String> args) async {
    try {
      return '${(await _run(exe, args)).stdout}';
    } catch (_) {
      return '';
    }
  }

  /// The IPv4 interface [name], or null when it has no address.
  Future<NetworkInterface?> _find(String name) async {
    for (final i in await _interfaces()) {
      if (i.name == name && i.addresses.any((a) => a.type == InternetAddressType.IPv4)) return i;
    }
    return null;
  }

  static InternetAddress _ipv4(NetworkInterface i) =>
      i.addresses.firstWhere((a) => a.type == InternetAddressType.IPv4 && !a.isLinkLocal,
          orElse: () => i.addresses.firstWhere((a) => a.type == InternetAddressType.IPv4));

  Future<PhysicalLink?> _macos() async {
    final route = parseNetstatDefault(await _out('/usr/sbin/netstat', ['-rn', '-f', 'inet']));
    if (route == null) return null;
    final iface = await _find(route.interface);
    if (iface == null) return null;
    final via = parseRouteGetInterface(await _out('/sbin/route', ['-n', 'get', routeProbeAddress]));
    final tunnel = via != null && via != route.interface;
    String? service;
    if (tunnel) {
      // Network Extension VPNs (V2Box, WireGuard, …) and L2TP have names
      // here; IRNet's own Tunnel and command-line VPNs don't.
      final services = parseConnectedVpnServices(await _out('/usr/sbin/scutil', ['--nc', 'list']));
      service = services.isEmpty ? null : services.first;
    }
    if (!_ports.containsKey(route.interface)) {
      _ports = LocalNetworkReader.parseHardwarePorts(
          await _out('/usr/sbin/networksetup', ['-listallhardwareports']));
    }
    final port = _ports[route.interface];
    return PhysicalLink(
      interface: route.interface,
      index: iface.index,
      address: _ipv4(iface),
      gateway: route.gateway,
      kind: linkKindOf(route.interface, port),
      label: port,
      tunnelInPath: tunnel,
      tunnelName: tunnel ? via : null,
      vpnService: service,
      systemProxy: parseScutilProxy(await _out('/usr/sbin/scutil', ['--proxy'])),
    );
  }

  Future<PhysicalLink?> _linux() async {
    final route = parseIpRouteDefault(await _out('ip', ['-4', 'route', 'show', 'default']));
    if (route == null) return null;
    final iface = await _find(route.interface);
    if (iface == null) return null;
    final via = parseIpRouteGetDevice(await _out('ip', ['-4', 'route', 'get', routeProbeAddress]));
    final tunnel = via != null && via != route.interface;
    return PhysicalLink(
      interface: route.interface,
      index: iface.index,
      address: _ipv4(iface),
      gateway: route.gateway,
      kind: linkKindOf(route.interface),
      tunnelInPath: tunnel,
      tunnelName: tunnel ? via : null,
    );
  }

  Future<PhysicalLink?> _windows() async {
    final r = await _run('powershell', ['-NoProfile', '-NonInteractive', '-Command', windowsLinkScript]);
    return parseWindowsLink('${r.stdout}');
  }

  Future<PhysicalLink?> _android() async {
    final m = await _channel.invokeMapMethod<String, Object?>('physicalLink');
    if (m == null) return null;
    return parseAndroidLink(m);
  }

  // ───────────────────────────── parsers ─────────────────────────────

  /// macOS `netstat -rn -f inet`: the first default route that isn't on a
  /// tunnel, with its router when the gateway is an address.
  @visibleForTesting
  static ({String interface, InternetAddress? gateway})? parseNetstatDefault(String out) {
    for (final line in out.split('\n')) {
      final cols = line.trim().split(RegExp(r'\s+'));
      if (cols.length < 4 || cols.first != 'default') continue;
      final iface = cols[3];
      if (isTunnelInterface(iface)) continue;
      return (interface: iface, gateway: _gateway(cols[1]));
    }
    return null;
  }

  /// macOS `route -n get <address>`: the interface traffic to it leaves by.
  @visibleForTesting
  static String? parseRouteGetInterface(String out) =>
      RegExp(r'^\s*interface:\s*(\S+)', multiLine: true).firstMatch(out)?.group(1);

  /// macOS `scutil --nc list`: the connected VPN services, named by app
  /// and configuration: `VPN (com.wireguard.macos) "VS9"` → "WireGuard VS9".
  @visibleForTesting
  static List<String> parseConnectedVpnServices(String out) {
    final names = <String>[];
    for (final line in out.split('\n')) {
      if (!line.contains('(Connected)')) continue;
      final name = RegExp(r'"([^"]+)"').firstMatch(line)?.group(1)?.trim();
      final bundle = RegExp(r'\bVPN \(([^)]+)\)').firstMatch(line)?.group(1);
      final ppp = RegExp(r'PPP --> (\S+)').firstMatch(line)?.group(1);
      final app = bundle != null ? _vpnApps[bundle.toLowerCase()] : ppp;
      if (name == null || name.isEmpty) {
        if (app != null) names.add(app);
        continue;
      }
      final n = name.toLowerCase();
      if (app == null || n.contains(app.toLowerCase())) {
        names.add(n == app?.toLowerCase() ? app! : name);
      } else {
        names.add('$app $name');
      }
    }
    return names;
  }

  /// Network Extension VPN apps by bundle id.
  static const _vpnApps = {
    'com.wireguard.macos': 'WireGuard',
    'hossin.asaadi.v2box': 'V2Box',
    'apple.hiddify.com': 'Hiddify',
    'ch.protonvpn.mac': 'ProtonVPN',
    'net.openvpn.connect.app': 'OpenVPN',
    'com.cloudflare.1dot1dot1dot1.macos': 'WARP',
    'io.tailscale.ipn.macos': 'Tailscale',
    'io.tailscale.ipn.macsys': 'Tailscale',
    'com.v2raytun.ios': 'v2RayTun',
    'com.nssurge.surge-mac': 'Surge',
    'com.west2online.clashx': 'ClashX',
    'com.west2online.clashxpro': 'ClashX Pro',
  };

  /// macOS `scutil --proxy`: the first enabled HTTPS, HTTP or SOCKS proxy,
  /// or "automatic configuration" for a PAC file.
  @visibleForTesting
  static String? parseScutilProxy(String out) {
    final values = <String, String>{};
    for (final line in out.split('\n')) {
      final m = RegExp(r'^\s*(\w+)\s*:\s*(.+?)\s*$').firstMatch(line);
      if (m != null) values[m.group(1)!] = m.group(2)!;
    }
    for (final kind in const ['HTTPS', 'HTTP', 'SOCKS']) {
      if (values['${kind}Enable'] == '1' && values['${kind}Proxy'] != null) {
        final port = values['${kind}Port'];
        return port == null ? values['${kind}Proxy'] : '${values['${kind}Proxy']}:$port';
      }
    }
    if (values['ProxyAutoConfigEnable'] == '1') return 'automatic configuration';
    return null;
  }

  /// Linux `ip -4 route show default`: the first default route that isn't on
  /// a tunnel.
  @visibleForTesting
  static ({String interface, InternetAddress? gateway})? parseIpRouteDefault(String out) {
    for (final line in out.split('\n')) {
      final dev = RegExp(r'\bdev\s+(\S+)').firstMatch(line)?.group(1);
      if (dev == null || isTunnelInterface(dev)) continue;
      final via = RegExp(r'\bvia\s+(\S+)').firstMatch(line)?.group(1);
      return (interface: dev, gateway: via == null ? null : _gateway(via));
    }
    return null;
  }

  /// Linux `ip -4 route get <address>`: the device it leaves by.
  @visibleForTesting
  static String? parseIpRouteGetDevice(String out) => RegExp(r'\bdev\s+(\S+)').firstMatch(out)?.group(1);

  static InternetAddress? _gateway(String text) {
    final a = InternetAddress.tryParse(text);
    if (a == null || a.type != InternetAddressType.IPv4 || a.address == '0.0.0.0') return null;
    return a;
  }

  /// Adapters, IPv4 default routes and addresses, and the adapter traffic to
  /// [routeProbeAddress] takes, as JSON.
  @visibleForTesting
  static const windowsLinkScript = r"$ErrorActionPreference = 'SilentlyContinue'; "
      r'$adapters = @(Get-NetAdapter | ForEach-Object { [pscustomobject]@{ i = [int]$_.ifIndex; n = "$($_.Name)"; '
      r'd = "$($_.InterfaceDescription)"; h = [bool]$_.HardwareInterface; m = "$($_.MediaType)"; s = "$($_.Status)" } }); '
      r"$routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | ForEach-Object { "
      r'[pscustomobject]@{ i = [int]$_.ifIndex; g = "$($_.NextHop)"; m = [int]$_.RouteMetric + [int]$_.InterfaceMetric } }); '
      r'$ips = @(Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { [pscustomobject]@{ i = [int]$_.InterfaceIndex; a = "$($_.IPAddress)" } }); '
      r"$to = @(Find-NetRoute -RemoteIPAddress '" '$routeProbeAddress' r"')[0].InterfaceIndex; "
      r'[pscustomobject]@{ adapters = $adapters; routes = $routes; ips = $ips; to = $to } | ConvertTo-Json -Depth 4 -Compress';

  /// Windows: picks the default route on a real adapter (Wi-Fi, Ethernet)
  /// with the lowest metric, skipping VPN adapters (WireGuard, Wintun, TAP,
  /// IRNet's own); the tunnel is in the path when traffic abroad takes
  /// another adapter.
  @visibleForTesting
  static PhysicalLink? parseWindowsLink(String json) {
    final Object? data;
    try {
      data = jsonDecode(json.trim());
    } catch (_) {
      return null;
    }
    if (data is! Map) return null;
    List<Map> list(Object? v) => v is List ? v.whereType<Map>().toList() : (v is Map ? [v] : const []);
    final adapters = {for (final a in list(data['adapters'])) (a['i'] as num?)?.toInt(): a};
    final routes = list(data['routes'])..sort((a, b) => ((a['m'] as num?) ?? 0).compareTo((b['m'] as num?) ?? 0));
    bool virtual(Map a) =>
        RegExp(r'wintun|tap-windows|wireguard|openvpn|tunnel|vpn|irnet|virtual|tailscale|zerotier', caseSensitive: false)
            .hasMatch('${a['n']} ${a['d']}');
    Map? pick(bool Function(Map adapter) ok) {
      for (final r in routes) {
        final a = adapters[(r['i'] as num?)?.toInt()];
        if (a == null || '${a['s']}' != 'Up' || !ok(a)) continue;
        return r;
      }
      return null;
    }

    final route = pick((a) => a['h'] == true && !virtual(a)) ?? pick((a) => !virtual(a));
    if (route == null) return null;
    final index = (route['i'] as num).toInt();
    final adapter = adapters[index]!;
    InternetAddress? address;
    for (final ip in list(data['ips'])) {
      if ((ip['i'] as num?)?.toInt() != index) continue;
      final a = InternetAddress.tryParse('${ip['a']}');
      if (a != null && !a.isLinkLocal) {
        address = a;
        break;
      }
    }
    if (address == null) return null;
    final to = (data['to'] as num?)?.toInt();
    final tunnel = to != null && to != index;
    final name = '${adapter['n']}';
    return PhysicalLink(
      interface: name,
      index: index,
      address: address,
      gateway: _gateway('${route['g']}'),
      kind: linkKindOf(name, '${adapter['m']} ${adapter['d']}'),
      label: name,
      tunnelInPath: tunnel,
      tunnelName: tunnel ? (adapters[to]?['n'] as String?) : null,
    );
  }

  /// Android's `physicalLink`: the best network that isn't a VPN.
  @visibleForTesting
  static PhysicalLink? parseAndroidLink(Map<String, Object?> m) {
    final name = m['interface'] as String?;
    final address = InternetAddress.tryParse('${m['address']}');
    if (name == null || address == null) return null;
    final gateway = m['gateway'] == null ? null : _gateway('${m['gateway']}');
    final kind = switch (m['transport']) {
      'wifi' => LinkKind.wifi,
      'ethernet' => LinkKind.ethernet,
      'cellular' => LinkKind.mobile,
      _ => linkKindOf(name),
    };
    return PhysicalLink(
      interface: name,
      address: address,
      gateway: gateway,
      kind: kind,
      tunnelInPath: m['vpn'] == true,
      validated: m['validated'] as bool?,
    );
  }
}
