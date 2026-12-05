import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/shield/shield_device.dart';
import 'package:ir_net/shield/shield_monitor.dart';
import 'package:ir_net/shield/shield_probe.dart';
import 'package:ir_net/shield/shield_report.dart';
import 'package:ir_net/ui/shield_widgets.dart';
import 'package:ir_net/v2ray/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

const vpnA = (profileId: 'vpn-a', activeId: null, since: null);
const vpnB = (profileId: 'vpn-b', activeId: null, since: null);
const tunnel = (vpn: vpnA, mode: VpnMode.tunnel, proxy: '127.0.0.1:8080', udpProxy: null, android: false);
const bare = (vpn: null, mode: null, proxy: null, udpProxy: null, android: false);
const v4 = (ip: '8.8.8.8', country: 'NL', zone: 'Europe/Amsterdam');
const v6 = (ip: '2001:4860:4860::8888', country: 'NL', zone: 'Europe/Amsterdam');
const home = '9.9.9.9';
const clean = ShieldSample(
    ipv4: v4,
    ipv6: v6,
    system4: '8.8.8.8',
    system6: '2001:4860:4860::8888',
    udp: '8.8.8.8',
    systemDns: {'8.8.8.8'},
    exitDns: {'8.8.8.8'},
    systemPath: true);
final time = DateTime.utc(2026, 12, 2, 12);

ShieldReport assess(ShieldSample s,
        {ShieldRoute route = tunnel,
        bool? locationOn = false,
        ShieldOs os = ShieldOs.macos,
        String? zone = 'Europe/Amsterdam',
        Set<String> prior = const {home},
        Set<String> priorDns = const {}}) =>
    assessShield(
        route: route,
        sample: s,
        history: CountryHistory(),
        now: time,
        deviceZone: zone,
        locationOn: locationOn,
        os: os,
        priorAddresses: prior,
        priorDns: priorDns);

class FakeDevice extends ShieldDevice {
  int reads = 0;
  bool? locationOn = false;
  @override
  ShieldOs get os => ShieldOs.macos;
  @override
  Future<String?> timeZone() async => 'Europe/Amsterdam';
  @override
  Future<bool?> locationServicesOn() async {
    reads++;
    return locationOn;
  }
}

class PendingProbe extends ShieldProbe {
  final answer = Completer<ShieldSample>();
  bool closed = false;
  @override
  Future<ShieldSample> measure(ShieldRoute route) => answer.future;
  @override
  void close() => closed = true;
}

void main() {
  test('country changes count transitions, survive restart, age out and stay bounded', () {
    final h = CountryHistory();
    for (final c in ['NL', 'NL', 'DE', null, 'NL', 'US']) {
      h.observe(vpnA, time, ip: c, country: c);
    }
    expect(h.changes.length, 3);
    final restored = CountryHistory(h.encoded)
      ..observe(vpnA, time.add(const Duration(hours: 23)), ip: 'us', country: 'US');
    expect(restored.changes.length, 3);
    restored.observe(vpnB, time.add(const Duration(hours: 24)), ip: 'nl', country: 'NL');
    expect(restored.changes.length, 1);
    restored.observe(vpnA, time.add(const Duration(days: 3)), ip: 'de', country: 'DE');
    expect(restored.changes, isEmpty);
    for (var i = 0; i < 300; i++) {
      restored.observe(i.isEven ? vpnA : vpnB, time.add(Duration(days: 3, minutes: i)),
          ip: '$i', country: i.isEven ? 'US' : 'NL');
    }
    expect(restored.changes.length, CountryHistory.limit);
    expect(restored.switches.length, CountryHistory.limit);
    expect(CountryHistory('bad').last, isNull);
  });

  test('direct checks and same-profile reconnects preserve the last VPN baseline across restarts', () {
    final h = CountryHistory()..observe(vpnA, time, ip: 'a', country: 'DE');
    h.observe(null, time, ip: 'direct', country: 'IR');
    expect(h.last, 'DE');
    expect(h.check(null, 'IR').detail, contains('Tracking paused'));
    final restored = CountryHistory(h.encoded);
    restored
        .observe((profileId: vpnA.profileId, activeId: null, since: time), time, ip: 'new-a', country: 'DE');
    expect(restored.changes, isEmpty);
    expect(restored.switches, isEmpty);
    restored.observe(vpnB, time, ip: 'b', country: 'DE');
    expect(restored.changes, isEmpty);
    expect(restored.switches.length, 1);
    restored.observe(null, time, ip: 'direct', country: 'IR');
    restored.observe(vpnA, time, ip: 'a-fr', country: 'FR');
    expect(restored.changes.length, 1);
    expect(restored.switches.length, 2);
    restored.observe(vpnA, time, ip: 'a-de', country: 'DE');
    expect(restored.changes.length, 2);
    expect(restored.switches.length, 2);
    expect(restored.check(vpnA, 'DE').finding, ShieldFinding.match);
  });

  test('resolving an Auto member does not invent a switch before its server changes', () {
    const group = 'auto:group';
    final h = CountryHistory();
    for (final id in <String?>[null, 'a', null, 'a', 'b']) {
      h.observe((profileId: group, activeId: id, since: null), time);
    }
    expect(h.switches.length, 1);
    h.observe((profileId: 'b', activeId: null, since: time), time);
    expect(h.switches.length, 1);
    expect(h.changes, isEmpty);
  });

  test('rating requires evidence and respects location services, zone aliases and uncertainty', () {
    expect(assess(clean).level, 'High protection');
    expect(assess(clean, locationOn: null).level, 'Partial coverage');
    expect(assess(clean, zone: 'Asia/Tehran').level, 'Needs attention');
    final on = assess(clean, locationOn: true);
    expect(on.level, 'Needs attention');
    final location = on.checks.singleWhere((c) => c.name == 'Location services');
    expect(location.finding, ShieldFinding.review);
    expect(location.help!.fixes, [ShieldFix.locationSettings]);
    expect(location.help!.steps.first, contains('Privacy & Security → Location Services'));
    // Browsers can't tell, so the web build leaves the check out.
    expect(assess(clean, locationOn: null, os: ShieldOs.web).checks.map((c) => c.name),
        isNot(contains('Location services')));
    final us = ShieldProbe.parseExit({'ip': '8.8.8.8', 'time_zone': 'America/New_York'}, 4);
    final alias = assess(ShieldSample(ipv4: us), zone: 'US/Eastern');
    expect(alias.checks.firstWhere((c) => c.name == 'Time zone').finding, ShieldFinding.match);
    expect(assess(const ShieldSample()).leaks, 0);
    expect(assess(clean, route: bare).level, 'Partial coverage');
  });

  test('IPv4 and UDP agree with a VPN exit already seen before connecting', () {
    final sample = ShieldSample(ipv4: v4, system4: v4.ip, udp: v4.ip);
    final report = assess(sample, prior: {v4.ip});
    for (final name in ['IPv4', 'UDP (STUN)']) {
      expect(report.protocols.singleWhere((p) => p.name == name).finding, ShieldFinding.match);
    }
    expect(report.leaks, 0);
    expect(report.level, 'Partial coverage'); // IPv6 and DNS are still unverified.
  });

  test('counts protocols exposing the prior address and separates unverified resolver differences', () {
    const s = ShieldSample(ipv4: v4, system4: home, udp: home, systemDns: {'1.1.1.1'}, exitDns: {'8.8.4.4'});
    final r = assess(s, priorDns: {'1.1.1.1'});
    expect(r.leaks, 2);
    expect(r.level, 'Exposure detected');
    expect(r.protocols.firstWhere((c) => c.name == 'DNS resolvers').finding, ShieldFinding.review);
    final different = assess(s, prior: {});
    expect(different.leaks, 0);
    expect(different.level, 'Needs attention');
    const old6 = '2001:4860::42';
    expect(assess(const ShieldSample(ipv4: v4, system6: old6), prior: {old6}).leaks, 1);
    expect(assess(const ShieldSample(system6: old6), prior: {old6}).leaks, 0);
  });

  test('every finding to act on carries help, with fixes that fit the route and platform', () {
    const s = ShieldSample(ipv4: v4, system4: home, udp: home, systemDns: {'1.1.1.1'}, exitDns: {'8.8.4.4'});
    const proxy = (vpn: vpnA, mode: VpnMode.proxy, proxy: '127.0.0.1:8080', udpProxy: null, android: false);
    for (final route in [tunnel, proxy]) {
      final r = assess(s, route: route, priorDns: {'1.1.1.1'}, zone: 'Asia/Tehran', locationOn: true);
      for (final c in [...r.checks, ...r.protocols]) {
        final actionable = c.finding == ShieldFinding.review || c.finding == ShieldFinding.exposed;
        expect(c.help != null, actionable, reason: '${route.mode} ${c.name}');
      }
      final udp = r.protocols.singleWhere((c) => c.name == 'UDP (STUN)').help!;
      expect(udp.fixes.contains(ShieldFix.tunnelMode), route.mode == VpnMode.proxy);
      expect(udp.fixes, contains(ShieldFix.browserLeakTest));
      expect(udp.steps.any((step) => step.contains('kill switch')), isTrue);
    }
    final zone = assess(clean, zone: 'Asia/Tehran').checks.singleWhere((c) => c.name == 'Time zone').help!;
    expect(zone.why, contains('Asia/Tehran'));
    expect(zone.fixes, [ShieldFix.dateTimeSettings]);
    const phone = (vpn: vpnA, mode: VpnMode.tunnel, proxy: '127.0.0.1:8080', udpProxy: null, android: true);
    const onPhone = ShieldSample(ipv4: v4, system4: home, systemPath: true);
    final android = assess(onPhone, route: phone, os: ShieldOs.android).protocols.first.help!;
    expect(android.fixes, [ShieldFix.androidVpnSettings]);
    expect(android.steps.any((step) => step.contains('Always-on VPN')), isTrue);
  });

  test('validates STUN transaction, cookie, message length, address and padded attributes', () {
    final id = Uint8List.fromList(List.generate(12, (i) => i + 1));
    final packet = Uint8List.fromList([
      1,
      1,
      0,
      20,
      0x21,
      0x12,
      0xa4,
      0x42,
      ...id,
      0x80,
      0x22,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      0x20,
      0,
      8,
      0,
      1,
      0,
      0,
      8 ^ 0x21,
      8 ^ 0x12,
      8 ^ 0xa4,
      8 ^ 0x42
    ]);
    expect(stunMappedAddress(packet, id), '8.8.8.8');
    expect(stunMappedAddress(packet, Uint8List(12)), isNull);
    expect(stunMappedAddress(Uint8List.sublistView(packet, 0, packet.length - 1), id), isNull);
    packet[1] = 0x11;
    expect(stunMappedAddress(packet, id), isNull);
    expect(ShieldProbe.parseExit({'ip': '127.0.0.1'}, 4), isNull);
    expect(ShieldProbe.parseExit({'ip': '8.8.8.8'}, 6), isNull);
  });

  test('samples the proxy and OS independently with separate DNS sessions and a single UDP probe', () async {
    final requests = <(String?, Uri)>[];
    var udp = 0;
    final probe = ShieldProbe(
        clientFactory: (proxy) => MockClient((req) async {
              requests.add((proxy, req.url));
              if (req.url.path == '/dnsdetection/') {
                return http.Response(
                    jsonEncode({
                      'ip': {'1.1.1.1': 1}
                    }),
                    200);
              }
              if (req.url.host.startsWith('ipv6.')) return http.Response('unreachable', 503);
              return http.Response(
                  jsonEncode({'ip': proxy != null ? '8.8.8.8' : home, 'country_code': 'NL'}), 200);
            }),
        udpProbe: (proxy) async {
          udp++;
          expect(proxy, isNull);
          return home;
        });
    final s = await probe.measure(tunnel);
    expect(s.system4, home);
    expect(s.ipv4?.ip, '8.8.8.8');
    expect(s.system6, isNull);
    expect(requests.length, 6);
    final dns = requests.where((r) => r.$2.path == '/dnsdetection/');
    expect(dns.map((r) => r.$2.host).toSet().length, 2);
    expect(dns.map((r) => r.$1), unorderedEquals([null, tunnel.proxy]));
    expect(udp, 1);
  });

  testWidgets('Android excluded app uses only proxy paths and labels device coverage unverified',
      (tester) async {
    const channel = MethodChannel('ir_net/system_events');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => false);
    final proxies = <String?>[];
    final probe = ShieldProbe(clientFactory: (p) {
      proxies.add(p);
      return MockClient((_) async => http.Response('{}', 200));
    }, udpProbe: (p) async {
      expect(p, '127.0.0.1:99');
      return '8.8.8.8';
    });
    const path =
        (vpn: vpnA, android: true, mode: VpnMode.tunnel, proxy: '127.0.0.1:80', udpProxy: '127.0.0.1:99');
    final sample = await probe.measure(path);
    expect(proxies, [path.proxy]);
    expect(sample.systemPath, false);
    expect(assess(sample, route: path).protocols.first.finding, ShieldFinding.unknown);
  });

  testWidgets('background Android checks reuse the running process and drop the old location opt-in',
      (tester) async {
    SharedPreferences.setMockInitialValues({'shield.enabled': true, 'shield.location': true});
    final device = FakeDevice();
    final rounds = <PendingProbe>[];
    final monitor = ShieldMonitor(
        route: () => tunnel,
        routeChanges: () => const Stream.empty(),
        monitorInBackground: true,
        device: device,
        makeProbe: () {
          final p = PendingProbe();
          rounds.add(p);
          return p;
        });
    monitor.setBackground(true);
    await monitor.initialize();
    await tester.pump(Duration.zero);
    expect((await SharedPreferences.getInstance()).containsKey('shield.location'), isFalse);
    rounds.single.answer.complete(clean);
    await tester.pump(Duration.zero);
    expect(monitor.report, isNotNull);
    monitor.setOnline(false);
    await tester.pump(ShieldMonitor.interval);
    expect(rounds, hasLength(1));
    expect(monitor.status, 'Offline');
    monitor.dispose();
  });

  testWidgets('retains fast country changes, ignores same-IP disagreement, alerts once per exposure',
      (tester) async {
    SharedPreferences.setMockInitialValues({'shield.enabled': true});
    ShieldRoute path = bare;
    final alerts = <int>[];
    final rounds = <PendingProbe>[];
    final monitor = ShieldMonitor(
        route: () => path,
        routeChanges: () => const Stream.empty(),
        device: FakeDevice(),
        clock: tester.binding.clock.now,
        onExposure: alerts.add,
        makeProbe: () {
          final p = PendingProbe();
          rounds.add(p);
          return p;
        });
    await monitor.initialize();
    await tester.pump(Duration.zero);
    rounds.last.answer
        .complete(ShieldSample(ipv4: ShieldProbe.parseExit({'ip': home, 'country_code': 'IR'}, 4)));
    await tester.pump(Duration.zero);
    path = tunnel;
    void vpnIp(String ip, String country) =>
        monitor.onPublicIp(ip, country, token: monitor.lookupTokenFor(path.proxy));
    vpnIp('8.8.8.8', 'NL');
    vpnIp('8.8.8.8', 'BE');
    vpnIp('1.1.1.1', 'DE');
    vpnIp('1.1.1.1', 'DE');
    vpnIp('8.8.4.4', 'BE');
    vpnIp('8.8.8.8', 'NL');
    await tester.pump(ShieldMonitor.minSpacing);
    const exposed = ShieldSample(ipv4: v4, system4: home, udp: home);
    rounds.last.answer.complete(exposed);
    await tester.pump(Duration.zero);
    expect(alerts, [2]);
    final row = monitor.report!.checks.singleWhere((c) => c.name == 'IP country changes');
    expect(row.detail, startsWith('3 VPN country changes · 0 VPN switches'));
    expect(row.finding, ShieldFinding.review);
    await tester.pump(ShieldMonitor.interval);
    rounds.last.answer.complete(exposed);
    await tester.pump(Duration.zero);
    expect(alerts, [2]);
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('shield.vpnHistory.v2')!;
    expect(CountryHistory(stored).changes.length, 3);
    expect(stored, isNot(contains(v4.ip)));
    expect(stored, isNot(contains(home)));
    monitor.dispose();
  });

  testWidgets('late direct, cached and cancelled VPN observations cannot change the reconnect score',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'shield.enabled': true,
      'shield.countries': ['IR', '${time.millisecondsSinceEpoch}', '${time.millisecondsSinceEpoch}'],
    });
    ShieldRoute path = tunnel;
    final probes = <PendingProbe>[];
    final monitor = ShieldMonitor(
        route: () => path,
        routeChanges: () => const Stream.empty(),
        device: FakeDevice(),
        clock: tester.binding.clock.now,
        makeProbe: () {
          final p = PendingProbe();
          probes.add(p);
          return p;
        });
    await monitor.initialize();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('shield.countries'), false);
    await tester.pump(Duration.zero);
    final old = monitor.lookupTokenFor(path.proxy);
    monitor.onPublicIp(v4.ip, 'NL', token: old);
    path = bare;
    monitor.networkChanged();
    monitor.onPublicIp(home, 'IR', token: null);
    final cancelled = probes.single;
    path = tunnel;
    monitor.networkChanged();
    monitor.onPublicIp(home, 'IR', token: null);
    monitor.onPublicIp(home, 'BE', token: old);
    cancelled.answer
        .complete(ShieldSample(ipv4: ShieldProbe.parseExit({'ip': home, 'country_code': 'IR'}, 4)));
    await tester.pump(ShieldMonitor.minSpacing);
    probes.last.answer.complete(clean);
    await tester.pump(Duration.zero);
    final row = monitor.report!.checks.singleWhere((c) => c.name == 'IP country changes');
    expect(row.detail, startsWith('0 VPN country changes · 0 VPN switches'));
    expect(row.detail, contains('VPN exit NL'));
    monitor.dispose();
  });

  testWidgets('Check now runs immediately, prevents duplicate checks and restarts the interval',
      (tester) async {
    SharedPreferences.setMockInitialValues({'shield.enabled': true});
    final probes = <PendingProbe>[];
    final monitor = ShieldMonitor(
      route: () => tunnel,
      routeChanges: () => const Stream.empty(),
      device: FakeDevice(),
      clock: tester.binding.clock.now,
      makeProbe: () {
        final probe = PendingProbe();
        probes.add(probe);
        return probe;
      },
    );
    await monitor.initialize();
    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SingleChildScrollView(child: ShieldCard(monitor: monitor)))));
    await tester.pump(Duration.zero);
    probes.single.answer.complete(clean);
    await tester.pump(Duration.zero);
    final firstReport = monitor.report!;

    await tester.pump(const Duration(seconds: 5));
    final button = find.ancestor(of: find.text('Check now'), matching: find.bySubtype<TextButton>());
    await tester.tap(button);
    await tester.pump();
    expect(probes, hasLength(2));
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    await monitor.checkNow();
    expect(probes, hasLength(2));

    probes.last.answer.complete(clean);
    await tester.pump(Duration.zero);
    expect(monitor.report!.time, firstReport.time.add(const Duration(seconds: 5)));
    expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    await tester.pump(ShieldMonitor.interval - const Duration(seconds: 5));
    expect(probes, hasLength(2));
    await tester.pump(const Duration(seconds: 5));
    expect(probes, hasLength(3));

    monitor.setOnline(false);
    probes.last.answer.complete(clean);
    await tester.pump(Duration.zero);
    expect(tester.widget<TextButton>(button).onPressed, isNull);
    expect(monitor.report, isNull);
    await tester.pumpWidget(const SizedBox());
    monitor.dispose();
  });

  testWidgets('toggle, timers, location help, route churn, stale rounds, sleep and exit', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final probes = <PendingProbe>[];
    final device = FakeDevice();
    final monitor = ShieldMonitor(
        route: () => tunnel,
        routeChanges: () => const Stream.empty(),
        device: device,
        clock: tester.binding.clock.now,
        makeProbe: () {
          final p = PendingProbe();
          probes.add(p);
          return p;
        });
    await monitor.initialize();
    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SingleChildScrollView(child: ShieldCard(monitor: monitor)))));
    expect(find.text('Off'), findsOneWidget);
    await tester.pump(const Duration(hours: 1));
    expect(probes, isEmpty);
    device.locationOn = true;
    await tester.tap(find.byType(Switch).first);
    await tester.pump(Duration.zero);
    expect(probes, hasLength(1));
    expect(find.text('Use device location'), findsNothing);
    probes.first.answer.complete(clean);
    await tester.pump(Duration.zero);
    expect(device.reads, 1);
    expect(find.text('Needs attention'), findsOneWidget);
    expect(find.text('How to fix'), findsOneWidget);
    expect(find.text('Open location settings'), findsNothing);
    await tester.tap(find.text('How to fix'));
    await tester.pump();
    expect(find.textContaining('turn it off'), findsOneWidget);
    expect(find.text('Open location settings'), findsOneWidget);
    device.locationOn = false;
    await tester.pump(ShieldMonitor.interval);
    expect(probes, hasLength(2));
    probes[1].answer.complete(clean);
    await tester.pump(Duration.zero);
    expect(monitor.report?.level, 'High protection');
    expect(find.text('How to fix'), findsNothing);
    // A change right after a check waits out the one-minute spacing.
    monitor.networkChanged();
    await tester.pump(ShieldMonitor.minSpacing);
    expect(probes, hasLength(3));
    probes[2].answer.complete(clean);
    await tester.pump(Duration.zero);
    monitor.networkChanged();
    monitor.networkChanged();
    expect(monitor.report, isNull);
    await tester.pump(const Duration(seconds: 59));
    expect(probes, hasLength(3));
    await tester.pump(const Duration(seconds: 1));
    expect(probes, hasLength(4));
    monitor.setSleeping(true);
    expect(probes.last.closed, true);
    probes.last.answer.complete(clean);
    await tester.pump(const Duration(hours: 8));
    expect(monitor.status, 'Paused');
    expect(monitor.report, isNull);
    expect(probes, hasLength(4));
    monitor.setSleeping(false);
    await tester.pump(const Duration(seconds: 2));
    expect(probes, hasLength(5));
    await monitor.setEnabled(false);
    probes.last.answer.complete(clean);
    await tester.pump(const Duration(hours: 1));
    expect(monitor.status, 'Off');
    expect(monitor.report, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('shield.vpnHistory.v2'), isFalse);
    await tester.pumpWidget(const SizedBox());
    monitor.dispose();
  });
}
