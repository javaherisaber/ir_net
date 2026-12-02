import 'dart:math' as math;

import '../v2ray/models.dart';
import 'zone_aliases.dart';

enum ShieldFinding { match, review, exposed, unknown }

class ShieldCheck {
  const ShieldCheck(this.name, this.finding, this.detail);
  final String name;
  final ShieldFinding finding;
  final String detail;
}

typedef ShieldRoute = ({
  VpnMode? mode,
  String? proxy,
  String? udpProxy,
  bool android,
});

typedef DeviceFix = ({double lat, double lon, double accuracyKm, String? country});
typedef ExitInfo = ({
  String ip,
  String? country,
  String? zone,
  double? lat,
  double? lon,
  double? radiusKm,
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

/// Bounded, local 24-hour history. Keep one country code and change times.
class CountryHistory {
  String? last;
  int lastSeen = 0;
  final changes = <int>[];
  static const limit = 128;
  static const window = Duration(hours: 24);

  CountryHistory([List<String> stored = const []]) {
    if (stored.length < 2 || !validCountry(stored.first)) return;
    last = stored.first;
    lastSeen = int.tryParse(stored[1]) ?? 0;
    changes.addAll(stored.skip(2).take(limit).map(int.tryParse).whereType<int>());
  }

  static bool validCountry(String? s) => s != null && RegExp(r'^[A-Z]{2}$').hasMatch(s);
  List<String> get encoded => [
        if (last != null) ...[last!, '$lastSeen', ...changes.map((t) => '$t')]
      ];

  void observe(String? country, DateTime now) {
    final t = now.millisecondsSinceEpoch;
    final start = t - window.inMilliseconds;
    changes.removeWhere((c) => c <= start || c > t);
    if (!validCountry(country)) return;
    if (last != null && last != country && lastSeen > start && lastSeen <= t) {
      changes.add(t);
      if (changes.length > limit) changes.removeAt(0);
    }
    last = country;
    lastSeen = t;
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

ShieldCheck _ipPath(String name, String? actual, String? reference, Set<String> prior,
    {bool otherFamilyVerified = false}) {
  if (actual == null) {
    return ShieldCheck(name, ShieldFinding.unknown, 'No public address observed.');
  }
  if (reference == null && otherFamilyVerified && prior.contains(actual)) {
    return ShieldCheck(name, ShieldFinding.exposed,
        '$actual · the address seen before connecting is still visible on this path.');
  }
  if (reference == null) {
    return ShieldCheck(name, ShieldFinding.unknown, '$actual · no VPN reference for this address family.');
  }
  if (actual == reference && prior.contains(actual)) {
    return ShieldCheck(
        name, ShieldFinding.review, '$actual · the VPN path also shows the address seen before connecting.');
  }
  if (actual == reference) {
    return ShieldCheck(name, ShieldFinding.match, '$actual · matches the reference exit.');
  }
  if (prior.contains(actual)) {
    return ShieldCheck(name, ShieldFinding.exposed,
        '$actual · exposes the address seen before the VPN. The reference exit is $reference.');
  }
  return ShieldCheck(name, ShieldFinding.review,
      '$actual · differs from the reference exit $reference. A VPN can use multiple exits.');
}

ShieldCheck _dnsPath(ShieldSample s, Set<String> prior, Set<String> priorDns) {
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
        '$observed · a DNS query exposed the public address seen before the VPN.');
  }
  if (s.exitDns.isNotEmpty && other.intersection(priorDns).isNotEmpty) {
    return ShieldCheck(name, ShieldFinding.review,
        '$observed · a resolver used before connecting differs from the VPN resolver. Public DNS can be shared.');
  }
  return ShieldCheck(
      name, ShieldFinding.unknown, '$observed · resolver observed. Its route could not be verified.');
}

ShieldReport assessShield(
    {required ShieldRoute route,
    required ShieldSample sample,
    required CountryHistory history,
    required DateTime now,
    required String? deviceZone,
    required DeviceFix? fix,
    Set<String> priorAddresses = const {},
    Set<String> priorDns = const {}}) {
  final exit = sample.exit;
  final zone = exit?.zone;
  final count = history.changes.length;
  final scope = switch (route.mode) {
    VpnMode.tunnel => const ShieldCheck('VPN coverage', ShieldFinding.match,
        'IRNet tunnel is connected. App and destination exclusions still apply.'),
    VpnMode.proxy || VpnMode.service => const ShieldCheck(
        'VPN coverage', ShieldFinding.review, 'Only traffic sent to the IRNet proxy is covered.'),
    null => const ShieldCheck('VPN coverage', ShieldFinding.unknown,
        'IRNet has no connected tunnel. External VPN coverage is unverified.'),
  };
  final checks = [
    scope,
    _location(exit, fix),
    if (deviceZone == null || zone == null)
      const ShieldCheck('Time zone', ShieldFinding.unknown, 'Device or exit time zone unavailable.')
    else
      ShieldCheck(
          'Time zone',
          canonicalZone(deviceZone) == canonicalZone(zone) ? ShieldFinding.match : ShieldFinding.review,
          'Device $deviceZone · exit $zone'),
    ShieldCheck(
        'IP country changes',
        count >= 3
            ? ShieldFinding.review
            : exit?.country == null
                ? ShieldFinding.unknown
                : ShieldFinding.match,
        '${count == CountryHistory.limit ? '$count+' : count} observed in 24 hours'
            '${exit?.country == null ? '' : ' · current ${exit!.country}'}'
            '${count >= 3 ? ' · frequent changes' : ''}.'),
  ];
  if (sample.ipv4?.country != null && sample.ipv6?.country != null) {
    final same = sample.ipv4!.country == sample.ipv6!.country;
    checks.add(ShieldCheck('Exit countries by protocol', same ? ShieldFinding.match : ShieldFinding.review,
        'IPv4 ${sample.ipv4!.country} · IPv6 ${sample.ipv6!.country}'));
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
    } else {
      final same = udp == sample.ipv4!.ip;
      protocols.add(ShieldCheck('UDP (STUN)', same ? ShieldFinding.match : ShieldFinding.review,
          '$udp · ${same ? 'matches' : 'differs from'} the HTTPS IPv4 address.'));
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
      protocols.add(_ipPath('IPv4', sample.system4, sample.ipv4?.ip, priorAddresses));
      protocols.add(_ipPath('IPv6', sample.system6, sample.ipv6?.ip, priorAddresses,
          otherFamilyVerified: sample.ipv4 != null && !priorAddresses.contains(sample.ipv4!.ip)));
      protocols.add(_dnsPath(sample, priorAddresses, priorDns));
    }
    protocols.add(_ipPath(route.android && !sample.systemPath ? 'VPN UDP relay (STUN)' : 'UDP (STUN)',
        sample.udp, sample.ipv4?.ip, priorAddresses));
  }
  return ShieldReport(now, checks, protocols);
}

ShieldCheck _location(ExitInfo? exit, DeviceFix? fix) {
  const name = 'Device location';
  if (fix == null) {
    return const ShieldCheck(name, ShieldFinding.unknown, 'No recent device location available.');
  }
  if (fix.country != null && exit?.country != null) {
    return ShieldCheck(name, fix.country == exit!.country ? ShieldFinding.match : ShieldFinding.review,
        'Device ${fix.country} · exit ${exit.country}');
  }
  if (exit?.lat == null || exit?.lon == null || exit?.radiusKm == null) {
    return const ShieldCheck(name, ShieldFinding.unknown, 'No exit location with a known accuracy radius.');
  }
  double rad(double d) => d * math.pi / 180;
  final a = math.pow(math.sin(rad(exit!.lat! - fix.lat) / 2), 2) +
      math.cos(rad(fix.lat)) * math.cos(rad(exit.lat!)) * math.pow(math.sin(rad(exit.lon! - fix.lon) / 2), 2);
  final distance = 12742 * math.asin(math.sqrt(a.clamp(0, 1)));
  final uncertainty = exit.radiusKm! + fix.accuracyKm;
  // IP databases estimate an area. Only rate proximity when the accuracy
  // circles put the device clearly inside or outside the 100 km allowance.
  final finding = distance - uncertainty > 100
      ? ShieldFinding.review
      : distance + uncertainty <= 100
          ? ShieldFinding.match
          : ShieldFinding.unknown;
  return ShieldCheck(
      name,
      finding,
      'About ${distance.round()} km from the estimated exit'
      ' · ±${uncertainty.ceil()} km. Country uncertain. Comparing proximity within 100 km.');
}
