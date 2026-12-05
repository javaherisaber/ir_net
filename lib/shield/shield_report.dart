import 'dart:convert';

import '../v2ray/models.dart';
import 'zone_aliases.dart';

enum ShieldFinding { match, review, exposed, unknown }

enum ShieldOs { android, ios, macos, windows, linux, web }

/// One-tap fixes a help panel can offer. The card hides those this device
/// can't perform (iOS has no link into its Location or Date & Time settings).
enum ShieldFix { tunnelMode, locationSettings, dateTimeSettings, androidVpnSettings, browserLeakTest }

/// Why a finding matters and how to fix it, shown under the item.
class ShieldHelp {
  const ShieldHelp(this.why, this.steps, {this.fixes = const []});
  final String why;
  final List<String> steps;
  final List<ShieldFix> fixes;
}

class ShieldCheck {
  const ShieldCheck(this.name, this.finding, this.detail, {this.help});
  final String name;
  final ShieldFinding finding;
  final String detail;

  /// Present for findings the user can act on.
  final ShieldHelp? help;
}

/// Stable config IDs identify the VPN. The connection start identifies a
/// particular session, including a reconnect to that same config.
typedef ShieldVpn = ({String profileId, String? activeId, DateTime? since});

typedef ShieldRoute = ({
  ShieldVpn? vpn,
  VpnMode? mode,
  String? proxy,
  String? udpProxy,
  bool android,
});

typedef ExitInfo = ({
  String ip,
  String? country,
  String? zone,
});

class ShieldSample {
  const ShieldSample(
      {this.ipv4,
      this.ipv6,
      this.systemPath = false,
      this.system4,
      this.system6,
      this.udp,
      this.systemDns = const {},
      this.exitDns = const {}});
  // Reference paths use the core's HTTP inbound whenever IRNet is connected.
  final ExitInfo? ipv4, ipv6;
  final bool systemPath;
  final String? system4, system6, udp;
  final Set<String> systemDns, exitDns;
  ExitInfo? get exit => ipv4 ?? ipv6;
}

/// Keep the last attributable VPN observations across disconnects and restarts.
/// Only opaque config IDs, a country code and timestamps are written to disk.
class CountryHistory {
  String? last, _profile, _server, _lastIp;
  int _countryAt = 0, _vpnAt = 0;
  final changes = <int>[], switches = <int>[];
  static const limit = 128;
  static const window = Duration(hours: 24);

  CountryHistory([String? stored]) {
    if (stored == null) return;
    try {
      final data = jsonDecode(stored);
      if (data is! Map) return;
      final country = data['country'];
      last = country is String && validCountry(country) ? country : null;
      _countryAt = data['countryAt'] is int ? data['countryAt'] : 0;
      _profile = data['profile'] is String ? data['profile'] : null;
      _server = data['server'] is String ? data['server'] : null;
      _vpnAt = data['vpnAt'] is int ? data['vpnAt'] : 0;
      for (final (key, events) in [('changes', changes), ('switches', switches)]) {
        final saved = data[key];
        if (saved is List) events.addAll(saved.whereType<int>().take(limit));
      }
    } on FormatException {
      // Start fresh if the stored history is unreadable.
    }
  }

  static bool validCountry(String? s) => s != null && RegExp(r'^[A-Z]{2}$').hasMatch(s);
  String get encoded => jsonEncode({
        'country': last,
        'countryAt': _countryAt,
        'profile': _profile,
        'server': _server,
        'vpnAt': _vpnAt,
        'changes': changes,
        'switches': switches,
      });

  /// Returns true when something besides a baseline's last-seen time changed.
  bool observe(ShieldVpn? vpn, DateTime now, {String? ip, String? country}) {
    final t = now.millisecondsSinceEpoch;
    final start = t - window.inMilliseconds;
    bool recent(int at) => at > start && at <= t;
    final previousCount = changes.length + switches.length;
    changes.removeWhere((at) => !recent(at));
    switches.removeWhere((at) => !recent(at));
    var changed = previousCount != changes.length + switches.length;
    if (vpn == null) return changed;

    final server = vpn.activeId ?? (AutoSelect.isAuto(vpn.profileId) ? null : vpn.profileId);
    final sameProfile = vpn.profileId == _profile;
    final knownVpn = _profile != null && recent(_vpnAt);
    final switched = _server != null && server != null ? _server != server : !sameProfile;
    if (knownVpn && switched) _append(switches, t);
    // Auto may learn its active member after connecting. Resolving the member
    // of the same group for the first time is not a switch.
    final nextServer = server ?? (knownVpn && sameProfile ? _server : null);
    changed |= !knownVpn || !sameProfile || nextServer != _server;
    _profile = vpn.profileId;
    _server = nextServer;
    _vpnAt = t;

    if (ip == null || ip.isEmpty || !validCountry(country)) return changed;
    final knownCountry = last != null && recent(_countryAt);
    // Two lookup services sometimes disagree about the very same address.
    if (!knownCountry || ip != _lastIp) {
      if (knownCountry && last != country) _append(changes, t);
      changed |= !knownCountry || last != country;
      last = country;
    }
    _lastIp = ip;
    _countryAt = t;
    return changed;
  }

  static void _append(List<int> events, int t) {
    events.add(t);
    if (events.length > limit) events.removeAt(0);
  }

  ShieldCheck check(ShieldVpn? vpn, String? exitCountry) {
    String count(List<int> events) => events.length == limit ? '$limit+' : '${events.length}';
    final frequent = changes.length >= 3;
    final measured = vpn != null && validCountry(exitCountry);
    final status = frequent
        ? ShieldFinding.review
        : measured
            ? ShieldFinding.match
            : ShieldFinding.unknown;
    final current = vpn == null
        ? 'No active IRNet VPN. Tracking paused.'
        : measured
            ? 'VPN exit ${last ?? exitCountry}.'
            : 'VPN exit country unavailable.';
    return ShieldCheck(
        'IP country changes',
        status,
        '${count(changes)} VPN country ${changes.length == 1 ? 'change' : 'changes'} · '
            '${count(switches)} VPN ${switches.length == 1 ? 'switch' : 'switches'} in 24 hours. '
            '${frequent ? 'Frequent country changes. ' : ''}$current',
        help: frequent
            ? ShieldHelp(
                'Your VPN exit changed country ${count(changes)} times in 24 hours. Sites see you jump between '
                'countries, which can trigger security checks or lock accounts.',
                const [
                  'In VPN, pick one server instead of Auto, or keep to servers in a single country.',
                  'Avoid switching servers while you are signed in to sensitive accounts.',
                ])
            : null);
  }
}

class ShieldReport {
  const ShieldReport(this.time, this.checks, this.protocols);
  final DateTime time;
  final List<ShieldCheck> checks, protocols;
  int get leaks => protocols.where((p) => p.finding == ShieldFinding.exposed).length;
  String get level {
    final findings = [...checks, ...protocols].map((c) => c.finding);
    if (leaks > 0) return 'Exposure detected';
    if (findings.contains(ShieldFinding.review)) return 'Needs attention';
    if (findings.contains(ShieldFinding.unknown)) return 'Partial coverage';
    return 'High protection';
  }
}

/// Fix steps that depend on how traffic leaves this device.
class _Advice {
  const _Advice(this.route, this.os);
  final ShieldRoute route;
  final ShieldOs os;

  bool get irnet => route.mode != null;
  bool get tunnel => route.mode == VpnMode.tunnel;

  String? get killSwitch => switch (os) {
        ShieldOs.android when irnet =>
          'In Android\'s VPN settings, tap IRNet and turn on Always-on VPN and Block connections without VPN.',
        ShieldOs.macos ||
        ShieldOs.windows ||
        ShieldOs.linux when irnet =>
          'Turn on the kill switch in VPN, so nothing leaves while the VPN is down.',
        _ => null,
      };

  /// Keep every app's traffic inside IRNet's tunnel.
  List<String> get routeSteps => [
        if (!irnet) 'Connect with IRNet in Tunnel mode, or turn on leak protection in the VPN app you use.',
        if (irnet && !tunnel) 'Switch IRNet to Tunnel mode so every app goes through the VPN. It reconnects.',
        if (tunnel) 'Quit other VPN apps: two VPNs at once can send traffic around each other.',
        if (killSwitch != null) killSwitch!,
      ];

  List<ShieldFix> get routeFixes => [
        if (irnet && !tunnel) ShieldFix.tunnelMode,
        if (irnet && os == ShieldOs.android) ShieldFix.androidVpnSettings,
      ];

  ShieldHelp? coverage() => switch (route.mode) {
        VpnMode.proxy || VpnMode.service => ShieldHelp(
            route.mode == VpnMode.service
                ? 'Service mode only runs the local proxy: apps use the VPN only if you point them at it.'
                : os == ShieldOs.android
                    ? 'Proxy mode covers only apps you set to use IRNet\'s local SOCKS proxy. The rest of the '
                        'phone, including calls and other UDP, goes out on your real connection.'
                    : 'Proxy mode covers only apps that follow the system proxy. Other apps, and UDP such as '
                        'WebRTC calls, go out on your real connection.',
            routeSteps,
            fixes: routeFixes),
        _ => null,
      };

  ShieldHelp? location(bool on) => on
      ? ShieldHelp(
          'A VPN changes your IP address, not where your device says it is. With location services on, '
          'apps and websites you allow can read your real position.',
          [
              switch (os) {
                ShieldOs.android => 'Swipe down from the top of the screen and tap Location to turn it off, '
                    'or turn it off in Location settings.',
                ShieldOs.ios => 'Open Settings → Privacy & Security → Location Services and turn it off.',
                ShieldOs.macos => 'Open System Settings → Privacy & Security → Location Services and turn it off.',
                ShieldOs.windows => 'Open Settings → Privacy & security → Location and turn off Location services.',
                ShieldOs.linux => 'Open Settings → Privacy → Location and turn off Location Services.',
                ShieldOs.web => 'Turn off location services in this device\'s settings.',
              },
              'If you need it for maps or ride apps, turn it on only while you use them.',
            ],
          fixes: const [
              ShieldFix.locationSettings
            ])
      : null;

  ShieldHelp timeZone(String device, String exit) => ShieldHelp(
          'Websites can read this device\'s time zone ($device). It doesn\'t fit where your VPN exits ($exit), '
          'which hints that you use a VPN.',
          [
            'Pick a VPN server in a country that uses your time zone, so the two match.',
            'Or set this device to $exit in Date & Time settings'
                '${os == ShieldOs.ios ? ' (Settings → General → Date & Time)' : ''}: turn off setting the time '
                'zone automatically first. Your clock then shows that zone\'s time.',
          ],
          fixes: const [
            ShieldFix.dateTimeSettings
          ]);

  ShieldHelp protocolCountries(String v4, String v6) => ShieldHelp(
          'IPv4 traffic exits in $v4 and IPv6 traffic in $v6. A site that sees both can tell you use a VPN.', const [
        'Use a server whose IPv4 and IPv6 exits are in the same country.',
        'Or turn off IPv6 on this device or your router, so only IPv4 is used.',
      ]);

  ShieldHelp exposed(String name) {
    final udp = name.contains('UDP');
    return ShieldHelp(
        udp
            ? 'UDP traffic, used by WebRTC calls and games, left outside the VPN and showed the address you '
                'had before connecting.'
            : '$name traffic left outside the VPN and showed the address you had before connecting.',
        [
          ...routeSteps,
          if (name == 'IPv6') 'If your VPN server has no IPv6, turn off IPv6 on this device or your router.',
          if (udp) 'Run the browser leak test. If it shows your real address, turn off WebRTC in the browser.',
        ],
        fixes: [
          ...routeFixes,
          if (udp) ShieldFix.browserLeakTest
        ]);
  }

  ShieldHelp differs(String name) {
    final udp = name.contains('UDP');
    return ShieldHelp(
        '$name left from a different address than the VPN reference. VPN servers with several exit '
        'addresses cause this and it is then harmless; an address from your own internet provider would be a leak.',
        [
          'Tap Check now again. If the address changes between your VPN\'s exits, this is harmless.',
          ...routeSteps,
          if (udp) 'Run the browser leak test to see what WebRTC shows sites.',
        ],
        fixes: [
          ...routeFixes,
          if (udp) ShieldFix.browserLeakTest
        ]);
  }

  ShieldHelp dns({required bool exposed}) => ShieldHelp(
      exposed
          ? 'A DNS lookup went out on your real connection, so your internet provider can see which sites '
              'you open.'
          : 'A DNS server you used before connecting still answered. Shared public DNS such as 8.8.8.8 can '
              'cause this, so it may be harmless.',
      [
        ...routeSteps,
        'If you set DNS servers by hand on this device or your router, remove them so the VPN\'s DNS is used.',
        if (os == ShieldOs.android) 'Set Private DNS to Off or Automatic in Settings → Connections.',
      ],
      fixes: routeFixes);

  /// Another VPN app: UDP and HTTPS used different exits.
  ShieldHelp externalUdp() => const ShieldHelp(
          'UDP left from a different address than HTTPS: the VPN you use may not carry UDP, so WebRTC calls '
          'can show your real address.',
          [
            'Turn on UDP or WebRTC leak protection in that VPN app, if it has one.',
            'Or connect with IRNet in Tunnel mode.',
            'Run the browser leak test to see what sites can read.',
          ],
          fixes: [
            ShieldFix.browserLeakTest
          ]);
}

ShieldCheck _ipPath(String name, String? actual, String? reference, Set<String> prior, _Advice advice,
    {bool otherFamilyVerified = false}) {
  if (actual == null) {
    return ShieldCheck(name, ShieldFinding.unknown, 'No public address observed.');
  }
  if (reference == null && otherFamilyVerified && prior.contains(actual)) {
    return ShieldCheck(name, ShieldFinding.exposed,
        '$actual · the address seen before connecting is still visible on this path.',
        help: advice.exposed(name));
  }
  if (reference == null) {
    return ShieldCheck(name, ShieldFinding.unknown, '$actual · no VPN reference for this address family.');
  }
  if (actual == reference) {
    return ShieldCheck(name, ShieldFinding.match, '$actual · matches the reference exit.');
  }
  if (prior.contains(actual)) {
    return ShieldCheck(name, ShieldFinding.exposed,
        '$actual · exposes the address seen before the VPN. The reference exit is $reference.',
        help: advice.exposed(name));
  }
  return ShieldCheck(name, ShieldFinding.review,
      '$actual · differs from the reference exit $reference. A VPN can use multiple exits.',
      help: advice.differs(name));
}

ShieldCheck _dnsPath(ShieldSample s, Set<String> prior, Set<String> priorDns, _Advice advice) {
  const name = 'DNS resolvers';
  if (s.systemDns.isEmpty) {
    return const ShieldCheck(name, ShieldFinding.unknown, 'No resolver answered the test.');
  }
  final observed = s.systemDns.join(', ');
  final exits = {if (s.ipv4 != null) s.ipv4!.ip, if (s.ipv6 != null) s.ipv6!.ip};
  final other = s.systemDns.difference({...s.exitDns, ...exits});
  if (s.systemDns.difference(exits).isEmpty ||
      (other.isEmpty && priorDns.isNotEmpty && s.systemDns.intersection(priorDns).isEmpty)) {
    return ShieldCheck(name, ShieldFinding.match, '$observed · also observed on the VPN path.');
  }
  if (other.isEmpty) {
    return ShieldCheck(name, ShieldFinding.unknown,
        '$observed · both paths use this resolver. Its address alone cannot establish the route.');
  }
  if (s.exitDns.isNotEmpty && other.intersection(prior).isNotEmpty) {
    return ShieldCheck(name, ShieldFinding.exposed,
        '$observed · a DNS query exposed the public address seen before the VPN.',
        help: advice.dns(exposed: true));
  }
  if (s.exitDns.isNotEmpty && other.intersection(priorDns).isNotEmpty) {
    return ShieldCheck(name, ShieldFinding.review,
        '$observed · a resolver used before connecting differs from the VPN resolver. Public DNS can be shared.',
        help: advice.dns(exposed: false));
  }
  return ShieldCheck(
      name, ShieldFinding.unknown, '$observed · resolver observed. Its route could not be verified.');
}

/// Location services aren't compared with anything: the shield never reads
/// a position. With them on, apps can learn where the device really is.
ShieldCheck? _locationServices(bool? on, _Advice advice) {
  const name = 'Location services';
  // Browsers don't say whether the device's location services are on.
  if (advice.os == ShieldOs.web) return null;
  if (on == null) {
    return const ShieldCheck(name, ShieldFinding.unknown, 'Couldn\'t tell whether location services are on.');
  }
  return on
      ? ShieldCheck(name, ShieldFinding.review, 'On · apps you allow can read where you really are.',
          help: advice.location(true))
      : const ShieldCheck(name, ShieldFinding.match, 'Off · apps can\'t read this device\'s location.');
}

ShieldReport assessShield(
    {required ShieldRoute route,
    required ShieldSample sample,
    required CountryHistory history,
    required DateTime now,
    required String? deviceZone,
    required bool? locationOn,
    required ShieldOs os,
    Set<String> priorAddresses = const {},
    Set<String> priorDns = const {}}) {
  final advice = _Advice(route, os);
  final exit = sample.exit;
  final zone = exit?.zone;
  final scope = switch (route.mode) {
    VpnMode.tunnel => const ShieldCheck('VPN coverage', ShieldFinding.match,
        'IRNet tunnel is connected. App and destination exclusions still apply.'),
    VpnMode.proxy || VpnMode.service => ShieldCheck(
        'VPN coverage', ShieldFinding.review, 'Only traffic sent to the IRNet proxy is covered.',
        help: advice.coverage()),
    null => const ShieldCheck('VPN coverage', ShieldFinding.unknown,
        'IRNet has no connected tunnel. External VPN coverage is unverified.'),
  };
  final location = _locationServices(locationOn, advice);
  final checks = [
    scope,
    if (location != null) location,
    if (deviceZone == null || zone == null)
      const ShieldCheck('Time zone', ShieldFinding.unknown, 'Device or exit time zone unavailable.')
    else if (canonicalZone(deviceZone) == canonicalZone(zone))
      ShieldCheck('Time zone', ShieldFinding.match, 'Device $deviceZone · exit $zone')
    else
      ShieldCheck('Time zone', ShieldFinding.review, 'Device $deviceZone · exit $zone',
          help: advice.timeZone(deviceZone, zone)),
    history.check(route.vpn, route.proxy == null ? null : exit?.country),
  ];
  final c4 = sample.ipv4?.country, c6 = sample.ipv6?.country;
  if (c4 != null && c6 != null) {
    checks.add(c4 == c6
        ? ShieldCheck('Exit countries by protocol', ShieldFinding.match, 'IPv4 $c4 · IPv6 $c6')
        : ShieldCheck('Exit countries by protocol', ShieldFinding.review, 'IPv4 $c4 · IPv6 $c6',
            help: advice.protocolCountries(c4, c6)));
  }
  final protocols = <ShieldCheck>[];
  if (route.proxy == null) {
    // External tunnels may not expose a control socket. Report what another
    // service can observe and compare transports without certifying a route.
    for (final (name, address) in [('IPv4', sample.ipv4?.ip), ('IPv6', sample.ipv6?.ip)]) {
      protocols.add(ShieldCheck(name, ShieldFinding.unknown,
          address == null ? 'No public address observed.' : '$address · no independent VPN reference.'));
    }
    protocols.add(ShieldCheck(
        'DNS resolvers',
        ShieldFinding.unknown,
        sample.exitDns.isEmpty
            ? 'No resolver observed.'
            : '${sample.exitDns.join(', ')} · resolver route unverified.'));
    final udp = sample.udp;
    if (udp == null || sample.ipv4 == null) {
      protocols.add(const ShieldCheck(
          'UDP (STUN)', ShieldFinding.unknown, 'No comparable UDP and HTTPS IPv4 addresses.'));
    } else if (udp == sample.ipv4!.ip) {
      protocols.add(ShieldCheck('UDP (STUN)', ShieldFinding.match, '$udp · matches the HTTPS IPv4 address.'));
    } else {
      protocols.add(ShieldCheck('UDP (STUN)', ShieldFinding.review, '$udp · differs from the HTTPS IPv4 address.',
          help: advice.externalUdp()));
    }
  } else {
    if (route.android && !sample.systemPath) {
      protocols.add(const ShieldCheck('Device IPv4, IPv6 and DNS', ShieldFinding.unknown,
          'IRNet uses a local proxy on Android. Test these paths from the browser or app you want to protect.'));
      if (sample.exitDns.isNotEmpty) {
        checks.add(ShieldCheck('VPN DNS resolvers', ShieldFinding.match,
            'Observed through the proxy · ${sample.exitDns.join(', ')}.'));
      }
    } else {
      protocols.add(_ipPath('IPv4', sample.system4, sample.ipv4?.ip, priorAddresses, advice));
      protocols.add(_ipPath('IPv6', sample.system6, sample.ipv6?.ip, priorAddresses, advice,
          otherFamilyVerified: sample.ipv4 != null && !priorAddresses.contains(sample.ipv4!.ip)));
      protocols.add(_dnsPath(sample, priorAddresses, priorDns, advice));
    }
    protocols.add(_ipPath(route.android && !sample.systemPath ? 'VPN UDP relay (STUN)' : 'UDP (STUN)',
        sample.udp, sample.ipv4?.ip, priorAddresses, advice));
  }
  return ShieldReport(now, checks, protocols);
}
