import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/v2ray/models.dart';
import 'package:ir_net/v2ray/routing_rules.dart';
import 'package:ir_net/v2ray/share_link.dart';
import 'package:ir_net/v2ray/system_proxy.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray/xray_config.dart';
import 'package:ir_net/v2ray/xray_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// DesktopVpnEngine with cores that only listen on their HTTP port: the
/// order in which connections and the OS proxy come and go.
void main() {
  late List<String> log;
  late _Cores cores;
  late _Proxy proxy;
  late V2rayStore store;
  late DesktopVpnEngine engine;
  late List<EngineEvent> events;

  final a = ShareLinkParser.parse('trojan://pw@192.0.2.1:443?security=tls&sni=a.example.com#A');
  final b = ShareLinkParser.parse('trojan://pw@192.0.2.2:443?security=tls&sni=b.example.com#B');
  const tunnel = ConnectOptions(mode: VpnMode.tunnel);
  const proxyMode = ConnectOptions(mode: VpnMode.proxy);
  const service = ConnectOptions(mode: VpnMode.service);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    log = [];
    cores = _Cores(log);
    proxy = _Proxy(log);
    store = V2rayStore();
    engine = DesktopVpnEngine(store, proxy: proxy, binary: 'xray', cores: cores);
    events = [];
    engine.events.listen(events.add);
  });

  tearDown(() => engine.disconnect());

  group('Tunnel mode', () {
    test('the new tunnel is up before the old one stops, in the other slot', () async {
      await engine.connect([a], tunnel);
      await engine.connect([a], const ConnectOptions(mode: VpnMode.tunnel, bypassApps: ['bank']));
      await engine.connect([b], tunnel);
      expect(log, [
        'up 1 first',
        'up 2 second', 'stop 1', //
        'up 3 first', 'stop 2',
      ]);
      expect(cores.started[1].config, contains('bank'));
      expect(cores.running, [cores.started.last]);
      expect(events, isEmpty, reason: 'a replaced core isn\'t a drop');
      expect(await store.loadRecovery(), {'core': 3});
    });

    test('the tunnel\'s DNS knows the names of the saved servers', () async {
      await engine.connect([
        a
      ], const ConnectOptions(mode: VpnMode.tunnel, savedServers: ['v6.example.com', '192.0.2.1', '2001:db8::1', 'v6.example.com']));
      final servers = (jsonDecode(cores.started.single.config) as Map)['dns']['servers'] as List;
      expect(servers.first['domains'], ['full:v6.example.com'], reason: 'names only, each once');
    });

    test('its setup can be done ahead of connecting', () async {
      await engine.prepare(VpnMode.proxy);
      await engine.prepare(VpnMode.service);
      expect(log, isEmpty, reason: 'they need no password');
      await engine.prepare(VpnMode.tunnel);
      expect(log, ['prepare']);
      cores.failWith = const XrayStartException('cancelled');
      await expectLater(engine.prepare(VpnMode.tunnel),
          throwsA(isA<VpnException>().having((e) => e.message, 'message', 'cancelled')));
      cores.failWith = null;
    });

    test('the two tunnels never share a port', () async {
      await engine.connect([a], tunnel);
      await engine.connect([b], tunnel);
      expect(cores.started[0].port, isNot(cores.started[1].port));
      expect(engine.diagnosticProxy, '127.0.0.1:${cores.started[1].port}');
    });

    test('a tunnel that doesn\'t come up leaves the one before on', () async {
      await engine.connect([a], tunnel);
      cores.dead = 1;
      await expectLater(engine.connect([b], tunnel), throwsA(isA<VpnChangeFailed>()));
      expect(cores.running, [cores.started.first]);
      expect(log, isNot(contains('stop 1')));
      expect(await store.loadRecovery(), {'core': 1});
      expect(events, isEmpty);

      await engine.connect([b], tunnel);
      expect(log.sublist(log.length - 2), ['up 3 second', 'stop 1'], reason: 'the slot is free again');
    });

    test('one that can\'t even start (its prompt was declined) too', () async {
      await engine.connect([a], tunnel);
      cores.failWith = const XrayStartException('declined');
      await expectLater(engine.connect([b], tunnel),
          throwsA(isA<VpnChangeFailed>().having((e) => e.message, 'message', 'declined')));
      expect(cores.running, [cores.started.first]);
    });

    test('when the old one ends meanwhile as well, the VPN is off, and says so', () async {
      await engine.connect([a], tunnel);
      cores
        ..dead = 1
        ..onStart = () => cores.started.first.crash();
      await expectLater(engine.connect([b], tunnel), throwsA(isNot(isA<VpnChangeFailed>())));
      expect(cores.running, isEmpty);
      expect(await store.loadRecovery(), isNull);
    });

    test('an old core that won\'t stop doesn\'t cost the new one', () async {
      await engine.connect([a], tunnel);
      cores.started.first.stopError = Exception('helper gone');
      await engine.connect([b], tunnel);
      expect(cores.running, contains(cores.started.last));
      expect(engine.diagnosticProxy, '127.0.0.1:${cores.started.last.port}');
    });

    test('a crash afterwards is the new tunnel\'s, not the old one\'s', () async {
      await engine.connect([a], tunnel);
      await engine.connect([b], tunnel);
      cores.started.last.crash();
      await pumpEventQueue();
      expect(events.single, isA<EngineStopped>());
    });

    test('the share entry listens beside the old one\'s, and the session says where', () async {
      final port = (await LocalPorts.free(1)).single;
      final options = ConnectOptions(mode: VpnMode.tunnel, shareEntry: (port: port, user: 'u', pass: 'p'));
      final first = await engine.connect([a], options);
      expect(first.sharePort, port);
      final second = await engine.connect([b], options);
      expect(second.sharePort, isNot(port));
      expect(cores.started.last.config, contains('${second.sharePort}'));
    });
  });

  group('Proxy mode', () {
    test('a change keeps the ports and never takes the OS proxy away', () async {
      final first = await engine.connect([a], proxyMode);
      final second = await engine.connect([a], const ConnectOptions(mode: VpnMode.proxy, bypassApps: ['bank']));
      expect(second.httpProxy, first.httpProxy);
      expect(second.socksProxy, first.socksProxy);
      expect(log.where((l) => l.startsWith('proxy')), ['proxy on', 'proxy on']);
      await engine.disconnect();
      expect(log.last, anyOf('proxy restored', 'stop 2'));
      expect(proxy.current, 'the user\'s');
    });

    test('a config that doesn\'t run goes back to the one before, the proxy on all along', () async {
      await engine.connect([a], proxyMode);
      cores.dead = 1;
      await expectLater(engine.connect([b], proxyMode), throwsA(isA<VpnChangeFailed>()));
      expect(cores.running.single.config, cores.started.first.config);
      expect(log, isNot(contains('proxy restored')));
      expect(proxy.current, 'IRNet\'s');
      // And it's watched as before.
      cores.running.single.crash();
      await pumpEventQueue();
      expect(events.single, isA<EngineStopped>());
    });

    test('when neither runs the VPN is off and the proxy is the user\'s again', () async {
      await engine.connect([a], proxyMode);
      cores.dead = 2;
      await expectLater(engine.connect([b], proxyMode), throwsA(isNot(isA<VpnChangeFailed>())));
      expect(proxy.current, 'the user\'s');
      expect(cores.running, isEmpty);
    });

    test('to Service mode puts the user\'s proxy back', () async {
      await engine.connect([a], proxyMode);
      final session = await engine.connect([a], service);
      expect(session.systemProxy, isFalse);
      expect(proxy.current, 'the user\'s');
    });
  });

  group('between Tunnel and Proxy mode', () {
    test('the tunnel stays until the proxy is set', () async {
      await engine.connect([a], tunnel);
      await engine.connect([a], proxyMode);
      expect(log, ['up 1 first', 'up 2 local', 'proxy on', 'stop 1']);
      expect(proxy.current, 'IRNet\'s');
    });

    test('a proxy that can\'t be set doesn\'t cost the tunnel', () async {
      await engine.connect([a], tunnel);
      proxy.failWith = const SystemProxyException('locked');
      await expectLater(engine.connect([a], proxyMode), throwsA(isA<VpnChangeFailed>()));
      expect(cores.running, [cores.started.first]);
      expect(proxy.current, 'the user\'s');
    });

    test('the proxy stays until the tunnel is up', () async {
      await engine.connect([a], proxyMode);
      await engine.connect([a], tunnel);
      expect(log, ['up 1 local', 'proxy on', 'up 2 first', 'proxy restored', 'stop 1']);
      expect(proxy.current, 'the user\'s');
    });
  });

  test('IRNet going down mid-change is undone for both connections', () async {
    await engine.connect([a], proxyMode);
    cores.hold = Completer();
    final change = engine.connect([a], tunnel);
    await pumpEventQueue();
    while (cores.started.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final record = await store.loadRecovery();
    expect(record!['core'], 2);
    expect((record['previous'] as Map)['proxy'], isNotNull, reason: 'the user\'s proxy isn\'t forgotten');
    cores.hold!.complete();
    await change;
    expect(await store.loadRecovery(), {'core': 2});
  });

  group('two tunnels side by side', () {
    Map<String, dynamic> tun(String os, TunnelSlot slot) {
      final config = XrayConfigBuilder.tunnel(a, httpPort: 1, os: os, slot: slot);
      return (config['inbounds'] as List).cast<Map<String, dynamic>>().firstWhere((i) => i['protocol'] == 'tun')['settings']
          as Map<String, dynamic>;
    }

    for (final os in ['windows', 'macos', 'linux']) {
      test('$os: own names, addresses and routes; either set covers everything', () {
        final first = tun(os, TunnelSlot.first), second = tun(os, TunnelSlot.second);
        if (os != 'macos') expect(first['name'], isNot(second['name']));
        expect(first['gateway'], isNot(second['gateway']));
        List<String> routes(Map<String, dynamic> t) => (t['autoSystemRoutingTable'] as List).cast<String>();
        // What Xray makes of a macOS default route.
        final split = [for (var bit = 0; bit < 8; bit++) '${1 << bit}.0.0.0/${8 - bit}'];
        final one = os == 'macos' ? split : routes(first);
        expect(one.toSet().intersection(routes(second).toSet()), isEmpty);
        for (final set in [one, routes(second)]) {
          for (final ip in ['1.0.0.1', '8.8.8.8', '37.10.0.1', '100.64.0.1', '127.1.1.1', '128.0.0.1', '192.168.1.1', '223.255.255.1']) {
            expect(set.where((r) => !r.contains(':')).any((r) => _inside(ip, r)), isTrue, reason: '$ip in $set');
          }
        }
        // IPv6 in both, or blocked in both, or it would leave beside the tunnel.
        for (final t in [first, second]) {
          expect(routes(t).any((r) => r.contains(':')), os != 'windows');
          if (os == 'windows') expect(t['autoSystemWfpBlockLeak'], contains('[::/0]:allexceptlan'));
        }
      });
    }

    test('the port that says the tunnel is ready has no tag, so it comes up last', () {
      final config = XrayConfigBuilder.tunnel(a, httpPort: 1, os: 'windows');
      final inbounds = (config['inbounds'] as List).cast<Map<String, dynamic>>();
      expect(inbounds.where((i) => i['protocol'] == 'tun').single['tag'], isNotNull);
      expect(inbounds.where((i) => i['protocol'] == 'http').single.containsKey('tag'), isFalse);
    });
  });

  test('in Proxy and Service mode a WireGuard server\'s name is looked up before it starts', () async {
    V2rayProfile wg(String host) => ShareLinkParser.parse('wireguard://yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D@'
        '$host:2408?publickey=xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D&address=172.16.0.2%2F32#wg');
    List<Object?> endpoints() => [
          for (final o in (jsonDecode(cores.started.last.config) as Map)['outbounds'] as List)
            if (o['protocol'] == 'wireguard') o['settings']['peers'][0]['endpoint']
        ];
    // The one name that needs no network.
    await engine.connect([wg('localhost')], proxyMode);
    expect(endpoints(), ['127.0.0.1:2408'], reason: 'Xray would ask the server for its own address, and never connect');
    await engine.connect([wg('localhost'), a], service);
    expect(endpoints(), ['127.0.0.1:2408'], reason: 'after a change of settings too');
    await engine.connect([wg('192.0.2.7')], proxyMode);
    expect(endpoints(), ['192.0.2.7:2408']);

    DesktopVpnEngine.forgetKnownAddresses();
    addTearDown(DesktopVpnEngine.forgetKnownAddresses);
    final asked = <String>[];
    Future<Map<String, List<String>>> addresses(List<V2rayProfile> profiles) =>
        DesktopVpnEngine.wireGuardAddresses(profiles, lookup: (name) async {
          asked.add(name);
          return name == 'up.example.com' ? [InternetAddress('192.0.2.8')] : throw const SocketException('no such name');
        });
    final other = ShareLinkParser.parse('trojan://pw@s.example.com:443?security=tls#S');
    expect(await addresses([other, wg('192.0.2.7'), wg('up.example.com')]), {'up.example.com': ['192.0.2.8']});
    expect(asked, ['up.example.com'], reason: 'the other names are the system\'s to look up');
    expect(await addresses([other, wg('down.example.com')]), isEmpty, reason: 'Auto goes on with the other server');
    await expectLater(addresses([wg('down.example.com')]), throwsA(isA<VpnException>()));
  });

  test('servers looked up ahead are found when lookups no longer work', () async {
    DesktopVpnEngine.forgetKnownAddresses();
    addTearDown(DesktopVpnEngine.forgetKnownAddresses);
    final named = ShareLinkParser.parse('trojan://pw@s.example.com:443?security=tls#S');
    await DesktopVpnEngine.rememberAddresses([named, a], lookup: (_) async => [InternetAddress('192.0.2.9')]);
    final pinned = await DesktopVpnEngine.pinServerAddresses([named],
        lookup: (_) async => throw const SocketException('no DNS'));
    expect(pinned.hosts['s.example.com'], ['192.0.2.9']);
  });
}

int _bits(String ip) => ip.split('.').fold(0, (n, o) => n << 8 | int.parse(o));

bool _inside(String ip, String cidr) {
  final parts = cidr.split('/');
  final shift = 32 - int.parse(parts[1]);
  return _bits(ip) >> shift == _bits(parts[0]) >> shift;
}

class _Cores extends DesktopCores {
  _Cores(this.log) : super('xray');
  final List<String> log;
  final started = <_Core>[];

  /// How many of the next cores end right after starting.
  int dead = 0;
  Object? failWith;

  /// Holds the next cores' ports back.
  Completer<void>? hold;
  void Function()? onStart;

  List<_Core> get running => started.where((c) => !c.hasExited).toList();

  Future<_Core> _start(String config, String where) async {
    if (failWith != null) throw failWith!;
    final inbounds = ((jsonDecode(config) as Map)['inbounds'] as List).cast<Map>();
    final ports = [for (final i in inbounds) if (i['protocol'] != 'tun') i['port'] as int];
    final http = inbounds.firstWhere((i) => i['protocol'] == 'http')['port'] as int;
    final core = _Core(log, started.length + 1, config, http);
    started.add(core);
    onStart?.call();
    if (dead > 0) {
      dead--;
      core.crash();
      return core;
    }
    unawaited((hold?.future ?? Future<void>.value()).then((_) async {
      if (core.hasExited) return;
      log.add('up ${core.pid} $where');
      // The HTTP port last, as it's what IRNet waits for.
      for (final port in [...ports.where((p) => p != http), http]) {
        core.servers.add(await ServerSocket.bind(InternetAddress.loopbackIPv4, port)
          ..listen((s) => s.destroy()));
      }
    }));
    return core;
  }

  @override
  Future<void> prepareTunnel() async {
    if (failWith != null) throw failWith!;
    log.add('prepare');
  }

  @override
  Future<XrayInstance> local(String config, {required String assetDir}) => _start(config, 'local');

  @override
  Future<({XrayInstance instance, Map<String, dynamic> recovery})> tunnel(String config,
      {required String assetDir, required TunnelSlot slot}) async {
    final core = await _start(config, slot.name);
    return (instance: core, recovery: <String, dynamic>{'core': core.pid});
  }
}

class _Core implements XrayInstance {
  _Core(this.log, this.pid, this.config, this.port);
  final List<String> log;
  final String config;
  final int port;
  final servers = <ServerSocket>[];
  Object? stopError;
  final _exited = Completer<void>();

  @override
  final int pid;

  void crash() {
    for (final s in servers) {
      unawaited(s.close());
    }
    if (!_exited.isCompleted) _exited.complete();
  }

  @override
  Future<void> get exited => _exited.future;

  @override
  bool get hasExited => _exited.isCompleted;

  @override
  String get logTail => '';

  @override
  String? get lastOutboundTag => null;

  @override
  Future<void> stop() async {
    if (stopError != null) throw stopError!;
    if (hasExited) return;
    log.add('stop $pid');
    for (final s in servers) {
      await s.close();
    }
    _exited.complete();
  }
}

class _Proxy implements SystemProxy {
  _Proxy(this.log);
  final List<String> log;
  String current = 'the user\'s';
  Object? failWith;

  @override
  Future<Map<String, dynamic>> snapshot() async => {'was': current};

  @override
  Future<void> apply(
      {required int httpPort,
      required int socksPort,
      required bool bypassLan,
      CompiledRules rules = CompiledRules.empty}) async {
    if (failWith != null) throw failWith!;
    log.add('proxy on');
    current = 'IRNet\'s';
  }

  @override
  Future<void> restore(Map<String, dynamic> snapshot) async {
    log.add('proxy restored');
    current = snapshot['was'] as String;
  }

  @override
  Future<bool> pointsAt(int httpPort) async => current == 'IRNet\'s';
}
