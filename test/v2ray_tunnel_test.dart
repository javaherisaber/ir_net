import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/v2ray/elevated_core.dart';
import 'package:ir_net/v2ray/kill_switch.dart';
import 'package:ir_net/v2ray/routing_rules.dart';
import 'package:ir_net/v2ray/share_link.dart';
import 'package:ir_net/v2ray/system_proxy.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray/xray_config.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

const _uuid = '2f6a8a0e-5b7c-4d1e-9f3a-1b2c3d4e5f60';

class _Commands {
  final calls = <List<String>>[];
  final outputs = <String, String>{};

  Future<ProcessResult> call(String exe, List<String> args) async {
    calls.add([exe, ...args]);
    return ProcessResult(0, 0, outputs[args.join(' ')] ?? '', '');
  }
}

const _order = '''
An asterisk (*) denotes that a network service is disabled.
(1) USB 10/100/1000 LAN
(Hardware Port: USB 10/100/1000 LAN, Device: en7)

(2) Wi-Fi
(Hardware Port: Wi-Fi, Device: en0)

(3) V2BOX
(Hardware Port: com.v2box, Device: )
''';

Future<void> _until(bool Function() done, {Duration timeout = const Duration(seconds: 15)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) throw StateError('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  final profile = ShareLinkParser.parse('vless://$_uuid@de1.example.com:443?security=tls&sni=de1.example.com#DE');

  group('server addresses', () {
    setUp(DesktopVpnEngine.forgetKnownAddresses);
    tearDown(DesktopVpnEngine.forgetKnownAddresses);

    Future<List<InternetAddress>> found(String host) async => [InternetAddress('203.0.113.7')];
    Future<List<InternetAddress>> broken(String host) async => throw const SocketException('lookup failed');
    Future<List<InternetAddress>> stuck(String host) => Completer<List<InternetAddress>>().future;

    test('a name that stops resolving keeps the addresses of its last lookup', () async {
      final first = await DesktopVpnEngine.pinServerAddresses([profile], lookup: found);
      expect(first.hosts, {
        'de1.example.com': ['203.0.113.7']
      });

      // The reconnect after a failed health check: DNS errors or is too slow.
      for (final lookup in [broken, stuck]) {
        final again = await DesktopVpnEngine.pinServerAddresses([profile],
            lookup: lookup, timeout: const Duration(milliseconds: 50));
        expect(again.hosts, first.hosts);
        expect(again.profiles.single.id, profile.id);
      }
    });

    test('a name never resolved still fails, and Auto leaves it out', () async {
      expect(
          () => DesktopVpnEngine.pinServerAddresses([profile], lookup: broken),
          throwsA(isA<VpnException>()
              .having((e) => e.message, 'message', contains('Couldn\'t look up the server address de1.example.com'))));

      final ip = ShareLinkParser.parse('vless://$_uuid@198.51.100.4:443?security=tls&sni=x.example.com#IP');
      final auto = await DesktopVpnEngine.pinServerAddresses([profile, ip], lookup: broken);
      expect(auto.profiles.map((p) => p.id), [ip.id]);
      expect(auto.hosts, isEmpty);
    });
  });

  group('tunnel config', () {
    test('routes the system through a TUN and answers its DNS', () {
      final c = XrayConfigBuilder.tunnel(profile,
          httpPort: 10809,
          os: 'macos',
          rules: PassThroughRules.compile(['geoip:ir'], [
            const GeoAsset(fileName: 'geoip.dat', kind: GeoKind.ip, size: 1, tags: ['ir'], importedAt: 0)
          ]),
          hosts: {
            'de1.example.com': ['203.0.113.10']
          });
      final tun = (c['inbounds'] as List).first;
      expect(tun['protocol'], 'tun');
      expect(tun['settings']['autoSystemRoutingTable'], ['0.0.0.0/0', '::/0']);
      expect(tun['settings'].containsKey('dns'), isFalse, reason: 'macOS ignores it; the helper sets DNS');
      expect(tun['sniffing']['routeOnly'], isTrue);
      final rules = c['routing']['rules'] as List;
      expect(rules.first, {
        'inboundTag': ['tun'],
        'port': 53,
        'outboundTag': 'dns-out'
      });
      expect(rules[rules.length - 2], {
        'ip': ['geoip:ir'],
        'outboundTag': 'direct'
      });
      expect(
          rules.last,
          {
            'inboundTag': ['tun'],
            'network': 'tcp',
            'source': ['::/0'],
            'ip': ['0.0.0.0/0'],
            'outboundTag': 'by-name',
          },
          reason: 'IP rules get the site\'s IPv4 address first, so nothing may match before it is looked up');
      expect(c['routing']['domainStrategy'], 'IPIfNonMatch');
      final outbounds = c['outbounds'] as List;
      expect(outbounds.map((o) => o['tag']), ['proxy', 'direct', 'block', 'dns-out', 'by-name', 'direct-by-name']);
      expect(outbounds[0]['streamSettings']['sockopt'], {
        'domainStrategy': 'UseIP',
        'happyEyeballs': {'tryDelayMs': 250}
      }, reason: 'else Xray dials one address at random, also an IPv6 one on a line without IPv6');
      expect(outbounds[1]['streamSettings'], {
        'sockopt': {'domainStrategy': 'UseIP'}
      });
      expect(c['dns']['hosts'], {
        'de1.example.com': ['203.0.113.10']
      });
      jsonEncode(c);
    });

    test('Android with cloned apps: Xray reads the VPN, nothing is excluded by package', () {
      final c = XrayConfigBuilder.androidTunnel(profile,
          socksPort: 10808,
          httpPort: 10809,
          httpAuth: (user: 'irnet', pass: 'p'),
          hosts: {
            'de1.example.com': ['203.0.113.10']
          },
          bypassAppIds: ['10391', '10402']);
      final inbounds = c['inbounds'] as List;
      expect(inbounds.map((i) => i['protocol']), ['tun', 'socks', 'http'],
          reason: 'the local proxies stay for IRNet\'s own requests and probes');
      final tun = inbounds.first;
      expect(tun['settings'].containsKey('autoOutboundsInterface'), isFalse, reason: 'needs netlink, refused to apps');
      expect(tun['settings'].containsKey('autoSystemRoutingTable'), isFalse, reason: 'Android\'s VpnService routes');
      expect(c['log']['access'], 'none', reason: 'it would log every connection on the phone');
      final rules = c['routing']['rules'] as List;
      expect(rules[0], {
        'inboundTag': ['tun'],
        'process': ['10391', '10402'],
        'outboundTag': 'direct',
      }, reason: 'bypassed apps (and their clones) go direct, DNS included, so this comes first');
      expect(rules[1], {
        'inboundTag': ['tun'],
        'port': 53,
        'outboundTag': 'dns-out'
      });
      final outbounds = c['outbounds'] as List;
      expect(outbounds.map((o) => o['tag']), ['proxy', 'direct', 'block', 'dns-out']);
      expect(outbounds[0]['streamSettings']['sockopt'],
          {...XrayConfigBuilder.pinnedSockopt, 'interface': 'irnet-unbound'},
          reason: 'the server\'s name is pinned: reaching it never needs DNS through the tunnel; '
              'the VPN service binds the connections to the network, and until then to nothing');
      expect(outbounds[1]['streamSettings']['sockopt'], {'domainStrategy': 'UseIP', 'interface': 'irnet-unbound'});
      expect(outbounds[2].containsKey('streamSettings'), isFalse, reason: 'blackhole connects nowhere');
      expect(outbounds[3]['streamSettings']['sockopt'], {'interface': 'irnet-unbound'});
      expect(c['dns']['hosts'], {
        'de1.example.com': ['203.0.113.10']
      });
      expect(
          (XrayConfigBuilder.androidTunnel(profile, socksPort: 1, httpPort: 2)['routing']['rules'] as List)
              .any((r) => r.containsKey('process')),
          isFalse);
      jsonEncode(c);
    });

    test('per-OS DNS handling', () {
      final win = (XrayConfigBuilder.tunnel(profile, httpPort: 1, os: 'windows')['inbounds'] as List).first['settings'];
      expect(win['name'], 'IRNet');
      expect(win['dns'], ['1.1.1.1', '8.8.8.8']);
      expect(win['autoSystemWfpBlockLeak'], ['dns', '[::/0]:allexceptlan']);

      final linux = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: 'linux', linuxResolved: true);
      expect((linux['inbounds'] as List).first['settings']['autoSystemDnsToGateway'], isTrue);
      expect((linux['inbounds'] as List).first['sniffing']['routeOnly'], isTrue);

      final bare = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: 'linux');
      expect((bare['inbounds'] as List).first['settings'].containsKey('autoSystemDnsToGateway'), isFalse);
      expect((bare['inbounds'] as List).first['sniffing']['routeOnly'], isFalse,
          reason: 'DNS may be poisoned here, so the proxy gets the sniffed name');
    });
  });

  group('a server without IPv6', () {
    const ipv4Only = [
      {'address': '1.1.1.1', 'queryStrategy': 'UseIPv4'},
      {'address': '8.8.8.8', 'queryStrategy': 'UseIPv4'},
    ];

    for (final slot in TunnelSlot.values) {
      test('Windows, ${slot.name} slot: apps are never sent to IPv6, and none leaves beside the tunnel', () {
        final c = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: 'windows', slot: slot);
        final tun = (c['inbounds'] as List).first['settings'];
        expect((tun['autoSystemRoutingTable'] as List).where((r) => '$r'.contains(':')), isEmpty,
            reason: 'the TUN accepts any connection, so apps would never fall back to IPv4');
        expect(tun['autoSystemWfpBlockLeak'], contains('[::/0]:allexceptlan'),
            reason: 'without the route, IPv6 would leave outside the VPN');
        expect(c['dns']['servers'], ipv4Only);
        expect(_byNameRules(c), isEmpty, reason: 'no IPv6 gets this far');
      });
    }

    for (final os in ['macos', 'linux']) {
      for (final slot in TunnelSlot.values) {
        test('$os, ${slot.name} slot: IPv6 stays in the tunnel, and sites opened over it go by name', () {
          final c = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: os, linuxResolved: true, slot: slot);
          final tun = (c['inbounds'] as List).first;
          expect((tun['settings']['autoSystemRoutingTable'] as List).where((r) => '$r'.contains(':')), isNotEmpty,
              reason: 'nothing else would keep IPv6 from leaving outside the VPN');
          expect(c['dns']['servers'], ipv4Only);
          expect(tun['sniffing']['routeOnly'], isTrue, reason: 'IPv4 connections go to the address the app chose');
          expect((c['routing']['rules'] as List).last, {
            'inboundTag': ['tun'],
            'network': 'tcp',
            'ip': ['::/0'],
            'outboundTag': 'by-name',
          });
          for (final tag in ['by-name', 'direct-by-name']) {
            final byName = (c['outbounds'] as List).singleWhere((o) => o['tag'] == tag);
            expect(byName['protocol'], 'loopback');
            expect(byName['settings']['inboundTag'], 'tun-$tag', reason: 'as "tun" it would come back here forever');
            expect(byName['settings']['sniffing'], {
              'enabled': true,
              'destOverride': ['http', 'tls'],
              'routeOnly': false,
            });
          }
          expect((c['routing']['rules'] as List)[1], {
            'inboundTag': ['tun-direct-by-name'],
            'outboundTag': 'direct',
          });
          expect((c['outbounds'] as List).first['tag'], 'proxy', reason: 'what no rule matches goes to the first');
        });
      }
    }

    test('by name comes after what goes direct and before what picks the VPN', () {
      Map<String, dynamic> config({List<String> onlyApps = const [], bool auto = false}) => XrayConfigBuilder.tunnel(
          profile,
          httpPort: 1,
          os: 'macos',
          bypassApps: const ['Zoom'],
          onlyApps: onlyApps,
          balanced: auto ? [profile, profile] : const []);
      List<Object?> targets(Map<String, dynamic> c) =>
          [for (final r in c['routing']['rules'] as List) r['outboundTag'] ?? r['balancerTag']];
      const bypassed = ['direct-by-name', 'direct'], lan = ['direct', 'direct'];
      expect(targets(config()), ['dns-out', 'direct', ...bypassed, ...lan, 'by-name']);
      // The second is for the core's own DNS lookups.
      expect(targets(config(auto: true)), ['dns-out', 'auto', 'direct', ...bypassed, ...lan, 'by-name', 'auto']);

      final only = config(onlyApps: ['Safari']);
      expect(targets(only),
          ['dns-out', 'direct', ...bypassed, ...lan, 'by-name', 'proxy', 'direct-by-name', 'direct']);
      expect(_byNameRules(only).single['process'], ['Safari'], reason: 'the other apps go direct');
    });

    test('what goes direct over IPv6 goes by name too: the user\'s own line may have no IPv6', () {
      Map<String, dynamic> config(String os) => XrayConfigBuilder.tunnel(profile,
          httpPort: 1,
          os: os,
          bypassApps: const ['Zoom'],
          rules: const CompiledRules(domains: ['domain:example.ir'], ips: ['203.0.113.0/24']));
      final rules = (config('macos')['routing']['rules'] as List).cast<Map<String, dynamic>>();
      final byName = [for (final r in rules) if (r['outboundTag'] == 'direct-by-name') r];
      const tcp = {'inboundTag': ['tun'], 'network': 'tcp', 'outboundTag': 'direct-by-name'};
      expect(byName, [
        {'process': ['Zoom'], ...tcp, 'ip': ['2000::/3']},
        {'domain': ['domain:example.ir'], ...tcp, 'ip': ['2000::/3']},
        // The site's own (IPv4) address, of a connection that came over IPv6.
        {'ip': ['203.0.113.0/24'], ...tcp, 'source': ['::/0']},
      ]);
      for (final r in byName) {
        final next = rules[rules.indexOf(r) + 1];
        expect(next['outboundTag'], 'direct', reason: 'the rest of it follows, as it was');
        expect(next.keys.first, r.keys.first);
        expect(next, hasLength(2));
      }
      expect(jsonEncode(config('windows')), isNot(contains('by-name')));
    });

    test('a WireGuard server gets no private IPv6 address, as it may have no IPv6 to use it for', () {
      List<Object?> addresses(String list, {bool auto = false}) {
        final wg = ShareLinkParser.parseText(
            '[Interface]\nPrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=\nAddress = $list\n'
            '[Peer]\nPublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=\n'
            'AllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = 192.0.2.1:51820\n',
            nameHint: 'w').profiles.single;
        final c = XrayConfigBuilder.tunnel(wg, httpPort: 1, os: 'macos', balanced: auto ? [wg, wg] : const []);
        return (c['outbounds'] as List).first['settings']['address'] as List;
      }

      expect(addresses('10.7.0.2/32, fdcc:ad94::2/128'), ['10.7.0.2/32']);
      expect(addresses('10.7.0.2/32, FD42:42:42::2/128', auto: true), ['10.7.0.2/32']);
      expect(addresses('172.16.0.2/32, 2606:4700:110:8a36::1/128'), hasLength(2),
          reason: 'one on the internet comes from a server that has IPv6');
      expect(addresses('fdcc:ad94::2/128'), hasLength(1), reason: 'it needs one address');
    });

    test('with IP rules, Auto and "only these apps" never look names up, so by name goes by the IPv6 address', () {
      for (final c in [
        XrayConfigBuilder.tunnel(profile,
            httpPort: 1,
            os: 'macos',
            rules: const CompiledRules(ips: ['203.0.113.0/24']),
            balanced: [profile, profile]),
        XrayConfigBuilder.tunnel(profile,
            httpPort: 1, os: 'macos', rules: const CompiledRules(ips: ['203.0.113.0/24']), onlyApps: const ['Safari']),
      ]) {
        final rule = _byNameRules(c).single;
        expect(rule['ip'], ['::/0']);
        expect(rule.containsKey('source'), isFalse);
      }
    });

    test('only IRNet\'s own servers keep their IPv6 addresses', () {
      for (final os in ['windows', 'macos', 'linux']) {
        final c = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: os, serverNames: const ['V6.Example.com']);
        final servers = c['dns']['servers'] as List;
        const names = {
          'queryStrategy': 'UseIP',
          'domains': ['full:v6.example.com'],
          'skipFallback': true,
        };
        expect(servers, [
          {'address': '1.1.1.1', ...names},
          {'address': '8.8.8.8', ...names, 'finalQuery': true},
          ...ipv4Only,
        ], reason: 'asking a third server would take a lookup past its time limit when the first is blocked');
      }
    });

    test('Linux without systemd-resolved sends everything by name already', () {
      final c = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: 'linux');
      expect((c['inbounds'] as List).first['sniffing']['routeOnly'], isFalse);
      expect(_byNameRules(c), isEmpty);
      expect((c['outbounds'] as List).map((o) => o['tag']), isNot(contains('by-name')));
      expect(c['dns']['servers'], ipv4Only);
    });

    test('a VPN server that only has an IPv6 address is still found', () {
      for (final os in ['windows', 'macos', 'linux']) {
        final c = XrayConfigBuilder.tunnel(profile, httpPort: 1, os: os, hosts: {
          'de1.example.com': ['2001:db8::10']
        });
        expect(c['dns'].containsKey('queryStrategy'), isFalse, reason: 'it would apply to the pinned hosts too');
        expect(c['dns']['hosts'], {
          'de1.example.com': ['2001:db8::10']
        });
      }
    });
  });

  group('privileged helper script', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('irnet_tun'));
    tearDown(() async => tmp.delete(recursive: true));

    /// A stand-in core that logs its arguments and environment, then waits.
    Future<String> fakeXray() async {
      final f = File('${tmp.path}/fake xray');
      await f.writeAsString('#!/bin/sh\necho "args: \$*"\necho "assets: \$XRAY_LOCATION_ASSET"\n'
          'echo "config: \$(cat "\$3")"\ntrap \'echo got TERM; exit 0\' TERM\nwhile :; do sleep 0.1; done\n');
      await Process.run('chmod', ['755', f.path]);
      return f.path;
    }

    test('is valid sh', () async {
      final script = ElevatedCoreLauncher.posixScript(
        binary: "/Applications/IRNet's.app/xray",
        config: '{"a":"it\'s \$HOME `x`"}',
        assetDir: '/tmp/a b',
        controlDir: '/tmp/c d',
        parentPid: 1,
        dnsServices: const ['Wi-Fi', 'USB 10/100/1000 LAN'],
      );
      final r = await Process.run('/bin/sh', ['-n', '-c', script]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }, skip: Platform.isWindows);

    test('runs the core with its config, then stops it on the stop file', () async {
      final control = Directory('${tmp.path}/control dir')..createSync();
      final config = jsonEncode({'log': 'it\'s "quoted" \$HOME'});
      final script = ElevatedCoreLauncher.posixScript(
        binary: await fakeXray(),
        config: config,
        assetDir: '${tmp.path}/assets dir',
        controlDir: control.path,
        parentPid: pid,
      );
      final helper = await Process.start('/bin/sh', ['-c', script]);
      final instance = ControlDirInstance(control, launcherExit: helper.exitCode);
      await _until(() => File('${control.path}/xray.log').existsSync() &&
          File('${control.path}/xray.log').readAsStringSync().contains('config:'));
      final log = File('${control.path}/xray.log').readAsStringSync();
      expect(log, contains('args: run -c '));
      expect(RegExp(r'args: run -c (\S+)').firstMatch(log)!.group(1), endsWith('.json'),
          reason: 'Xray picks the config format from the extension');
      expect(log, contains('assets: ${tmp.path}/assets dir'));
      expect(log, contains('config: $config'), reason: 'the config reaches the core byte for byte');
      expect(instance.pid, isNotNull);
      expect(instance.hasExited, isFalse);

      await instance.stop();
      expect(instance.hasExited, isTrue);
      expect(File('${control.path}/xray.log').readAsStringSync(), contains('got TERM'));
      expect(await helper.exitCode, 0);
      // The temporary config is gone.
      final conf = RegExp(r'args: run -c (\S+)').firstMatch(log)!.group(1)!;
      expect(File(conf).existsSync(), isFalse);
    }, skip: Platform.isWindows);

    test('stops the core when IRNet goes away', () async {
      final control = Directory('${tmp.path}/c')..createSync();
      final sleeper = await Process.start('sleep', ['30']);
      final script = ElevatedCoreLauncher.posixScript(
        binary: await fakeXray(),
        config: '{}',
        assetDir: tmp.path,
        controlDir: control.path,
        parentPid: sleeper.pid,
      );
      final helper = await Process.start('/bin/sh', ['-c', script]);
      final instance = ControlDirInstance(control, launcherExit: helper.exitCode);
      await _until(() => instance.pid != null);
      sleeper.kill();
      await instance.exited.timeout(const Duration(seconds: 10));
      expect(File('${control.path}/xray.log').readAsStringSync(), contains('got TERM'));
    }, skip: Platform.isWindows);

    test('a cancelled prompt reads as such', () async {
      final control = Directory('${tmp.path}/x')..createSync();
      final instance = ControlDirInstance(control, launcherExit: Future.value(126));
      await instance.exited.timeout(const Duration(seconds: 3));
      expect(instance.logTail, 'The administrator prompt was cancelled.');
    });

    test('Windows helper embeds the config and stops on the same signals', () {
      final ps = ElevatedCoreLauncher.windowsScript(
          binary: r"C:\Program Files\IRNet\xray.exe", config: '{"a":1}', assetDir: r"C:\Users\o'brien\assets");
      expect(ps, startsWith('param([int]\$ParentPid, [string]\$OutDir)'));
      expect(ps, contains("\$xray = 'C:\\Program Files\\IRNet\\xray.exe'"));
      expect(ps, contains("\$assets = 'C:\\Users\\o''brien\\assets'"));
      expect(ps, contains("@'\n{\"a\":1}\n'@"));
      expect(ps, contains("Test-Path (Join-Path \$OutDir 'stop')"));
      expect(ps, contains('Get-Process -Id \$ParentPid'));
      // UTF-16LE base64, as -EncodedCommand expects.
      expect(utf8.decode(base64.decode(ElevatedCoreLauncher.encodePowerShell('ab')).where((b) => b != 0).toList()),
          'ab');
    });
  });

  group('kill switch commands', () {
    test('macOS turns Wi-Fi radios off and other hardware services off, then back on', () async {
      final cmds = _Commands()..outputs['-listnetworkserviceorder'] = _order;
      final ks = MacKillSwitch(run: cmds.call);
      final state = await ks.cut();
      expect(state, {
        'wifi': ['en0'],
        'services': ['USB 10/100/1000 LAN']
      });
      expect(cmds.calls.skip(1).map((c) => c.sublist(1)), [
        ['-setairportpower', 'en0', 'off'],
        ['-setnetworkserviceenabled', 'USB 10/100/1000 LAN', 'off'],
      ]);
      cmds.calls.clear();
      await ks.restore(state);
      expect(cmds.calls.map((c) => c.sublist(1)), [
        ['-setnetworkserviceenabled', 'USB 10/100/1000 LAN', 'on'],
        ['-setairportpower', 'en0', 'on'],
      ]);
    });

    test('Linux uses NetworkManager', () async {
      final cmds = _Commands();
      final ks = LinuxKillSwitch(run: cmds.call);
      await ks.restore(await ks.cut());
      expect(cmds.calls, [
        ['nmcli', 'networking', 'off'],
        ['nmcli', 'networking', 'on'],
      ]);
    });

    test('macOS hardware services keep port and device', () {
      expect(MacSystemProxy.parseHardwareServices(_order), [
        (service: 'USB 10/100/1000 LAN', port: 'USB 10/100/1000 LAN', device: 'en7'),
        (service: 'Wi-Fi', port: 'Wi-Fi', device: 'en0'),
      ]);
    });
  });

  group('V2rayBloc mode and kill switch', () {
    late Directory tmp;
    late FakeEngine engine;
    late FakeKillSwitch ks;
    late V2rayBloc bloc;
    var waits = 0;

    Future<V2rayBloc> make() async {
      final b = V2rayBloc(engine: engine, killSwitch: () => ks, waitForNetwork: () async => waits++);
      await b.initialize();
      await Future<void>.delayed(Duration.zero);
      return b;
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('irnet_ks');
      engine = FakeEngine(tmp);
      ks = FakeKillSwitch();
      waits = 0;
      bloc = await make();
      await bloc.importText('trojan://pw@t.example.com:443#T');
    });

    tearDown(() async => tmp.delete(recursive: true));

    test('the platform default applies until a mode is picked', () async {
      expect(bloc.value.mode, VpnMode.proxy);
      await bloc.connect();
      expect(engine.connects.last.mode, VpnMode.proxy);
      expect(bloc.localProxy, '127.0.0.1:10809');

      await bloc.setMode(VpnMode.tunnel);
      expect(engine.connects.last.mode, VpnMode.tunnel, reason: 'reconnects in the new mode');
      expect(bloc.value.connection.mode, VpnMode.tunnel);
      expect(bloc.localProxy, isNull, reason: "IRNet's own traffic is already in the tunnel");
    });

    test('network off whenever the VPN is down, back on to connect', () async {
      await bloc.setKillSwitch(true);
      expect(ks.log, ['cut']);
      expect(bloc.value.networkCut, isTrue);

      await bloc.connect();
      expect(ks.log, ['cut', 'restore Wi-Fi,Ethernet']);
      expect(waits, 1);
      expect(bloc.value.connection.isConnected, isTrue);
      expect(bloc.value.networkCut, isFalse);

      // The connection drops and won't start again: IRNet keeps trying, and
      // reconnecting counts as on, so the network stays on for it.
      engine.failWith = const VpnException('boom');
      engine.events$.add(const EngineStopped('The Xray core stopped'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(ks.log.last, 'restore Wi-Fi,Ethernet');
      expect(bloc.value.networkCut, isFalse);

      // Disconnecting ends it, and the network goes off.
      await bloc.disconnect();
      expect(ks.log.last, 'cut');

      // A failed attempt by the user leaves it off again.
      await bloc.connect();
      expect(ks.log.sublist(ks.log.length - 2), ['restore Wi-Fi,Ethernet', 'cut']);

      // Without auto-reconnect a drop turns the network off at once.
      engine.failWith = null;
      await bloc.setAutoReconnect(false);
      await bloc.connect();
      engine.events$.add(const EngineStopped('The Xray core stopped'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(ks.log.last, 'cut');

      await bloc.connect();
      await bloc.disconnect();
      expect(ks.log.last, 'cut');

      await bloc.setKillSwitch(false);
      expect(ks.log.last, 'restore Wi-Fi,Ethernet');
      expect(bloc.value.networkCut, isFalse);
    });

    test('a password prompt comes before the network is back on; cancelled, it stays off', () async {
      await bloc.setMode(VpnMode.tunnel);
      await bloc.setKillSwitch(true);
      expect(ks.log, ['cut']);
      engine.onPrepare = (mode) async {
        expect(mode, VpnMode.tunnel);
        expect(ks.log, ['cut'], reason: 'nothing may use the network while the prompt waits');
        throw const VpnException('The password prompt was cancelled.');
      };
      await bloc.connect();
      expect(bloc.value.connection.phase, ConnectionPhase.failed);
      expect(bloc.value.connection.error, contains('cancelled'));
      expect(bloc.value.networkCut, isTrue);
      expect(ks.log, ['cut']);

      engine.onPrepare = (_) async => ks.log.add('prompt');
      await bloc.connect();
      expect(ks.log, ['cut', 'prompt', 'restore Wi-Fi,Ethernet']);
      expect(bloc.value.connection.isConnected, isTrue);
      expect(engine.connects.last.options.savedServers, ['t.example.com']);
    });

    test('a mode picked while the password prompt waits is used', () async {
      await bloc.setMode(VpnMode.tunnel);
      await bloc.setKillSwitch(true);
      final typed = Completer<void>(), asked = Completer<void>();
      engine.onPrepare = (_) {
        asked.complete();
        return typed.future;
      };
      final connecting = bloc.connect();
      await asked.future;
      final changing = bloc.setMode(VpnMode.proxy);
      typed.complete();
      await Future.wait([connecting, changing]);
      expect(engine.connects.map((c) => c.mode), [VpnMode.tunnel, VpnMode.proxy]);
      expect(bloc.value.connection.mode, VpnMode.proxy);
    });

    test('stays off across a restart and on quit', () async {
      await bloc.setKillSwitch(true);
      final again = await make();
      expect(again.value.networkCut, isTrue);
      expect(ks.log, ['cut'], reason: 'already off: not cut twice');

      await again.connect();
      expect(ks.log.last, 'restore Wi-Fi,Ethernet');
      await again.dispose();
      expect(ks.log.last, 'cut', reason: 'quitting leaves no VPN, so the network goes off');
    });

    test('failures are reported, not thrown', () async {
      ks.failWith = const KillSwitchException('nmcli missing');
      await bloc.setKillSwitch(true);
      expect(bloc.value.networkCut, isFalse);
      expect(bloc.value.killSwitchError, contains('nmcli missing'));
    });
  });
}

List<Map<String, dynamic>> _byNameRules(Map<String, dynamic> config) => [
      for (final r in (config['routing']['rules'] as List).cast<Map<String, dynamic>>())
        if (r['outboundTag'] == 'by-name') r
    ];
