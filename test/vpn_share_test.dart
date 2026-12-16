import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/v2ray/routing_rules.dart';
import 'package:ir_net/v2ray/share/share_config.dart';
import 'package:ir_net/v2ray/share/share_controller.dart';
import 'package:ir_net/v2ray/share/share_host.dart';
import 'package:ir_net/v2ray/share/share_models.dart';
import 'package:ir_net/v2ray/share/share_pairing.dart';
import 'package:ir_net/v2ray/share/wg_keys.dart';
import 'package:ir_net/utils/physical_link.dart';
import 'package:ir_net/v2ray/share_link.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray/xray_config.dart';
import 'package:ir_net/v2ray/xray_runner.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

List<int> _hex(String h) => [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)];
String _toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// The Xray core fetched for macOS builds (tool/fetch_xray.dart), if present.
final _xray = ['third_party/xray/macos/xray', Platform.environment['IRNET_XRAY'] ?? '']
    .where((p) => p.isNotEmpty && File(p).existsSync())
    .firstOrNull;

/// `xray run -test` on [config]: null when Xray accepts it, else its output.
Future<String?> _xrayRejects(Map<String, dynamic> config) async {
  final dir = await Directory.systemTemp.createTemp('irnet-share');
  try {
    final file = File('${dir.path}/c.json')..writeAsStringSync(jsonEncode(config));
    final r = await Process.run(_xray!, ['run', '-test', '-c', file.path]);
    final out = '${r.stdout}${r.stderr}';
    return r.exitCode == 0 && out.contains('Configuration OK') ? null : out;
  } finally {
    await dir.delete(recursive: true);
  }
}

class _FakeHost extends ShareHost {
  final runs = <ShareRunSpec>[];
  int stops = 0;
  DateTime? pairingUntil;
  ShareHostStatus current = const ShareHostStatus();

  @override
  Future<void> run(ShareRunSpec spec) async {
    runs.add(spec);
    current = ShareHostStatus(running: true, vpnOn: spec.vpnOn);
  }

  @override
  Future<void> stop() async {
    stops++;
    current = const ShareHostStatus();
  }

  @override
  Future<void> setPairing(DateTime? until) async => pairingUntil = until;

  @override
  Future<ShareHostStatus> status() async => current;

  @override
  Stream<ShareHostStatus> get statusChanges => const Stream.empty();

  @override
  Future<String> deviceName() async => 'Test phone';
}

/// Share settings in memory, so two controllers in one test are two devices.
class _MemStore extends V2rayStore {
  Map<String, dynamic>? share;
  Map<String, String> seen = {};

  @override
  Future<Map<String, dynamic>?> loadShare() async => share;

  @override
  Future<void> saveShare(Map<String, dynamic> value) async => share = jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

  @override
  Future<Map<String, String>> loadShareSeen() async => seen;

  @override
  Future<void> saveShareSeen(Map<String, String> value) async => seen = Map.of(value);
}

/// No router: pairing goes to the address it's given.
class _NoLinks extends PhysicalLinkReader {
  @override
  Future<PhysicalLink?> read() async => null;
}

/// Discovery without the network: [devices] answer, and each search's
/// share id is kept.
class _FakeFinder extends ShareFinder {
  _FakeFinder(this.devices);
  final List<FoundShare> devices;
  final asked = <String?>[];

  @override
  Future<List<FoundShare>> find(
      {String? hostId, List<InternetAddress> targets = const [], Duration wait = const Duration(milliseconds: 1200)}) async {
    asked.add(hostId);
    return devices.where((d) => hostId == null || d.hostId == hostId).toList();
  }
}

/// Pairs for real, except that nothing answers at [dead] and [lan] is
/// reached over loopback; keeps every address it tried. Its own port is the
/// standard one, so a QR code's port must be passed for pairing to reach a
/// test's server.
class _PickyClient extends PairingClient {
  _PickyClient({this.dead = const {}, this.lan});
  final Set<String> dead;
  final String? lan;
  final tried = <String>[];

  @override
  Future<PairingGrant> pair(InternetAddress host, String code,
      {required String name, required String publicKey, int? port}) async {
    tried.add(host.address);
    if (dead.contains(host.address)) throw PairingException('Couldn\'t reach ${host.address}.', unreachable: true);
    final to = host.address == lan ? InternetAddress.loopbackIPv4 : host;
    return super.pair(to, code, name: name, publicKey: publicKey, port: port);
  }
}

const _wifi = ShareAddress(address: '127.0.0.1', interface: 'en0', label: 'Wi-Fi', hotspot: false);

void main() {
  group('X25519', () {
    test('RFC 7748 section 5.2 vectors', () {
      expect(
        _toHex(WgKeys.x25519(_hex('a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4'),
            _hex('e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c'))),
        'c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552',
      );
      expect(
        _toHex(WgKeys.x25519(_hex('4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d'),
            _hex('e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493'))),
        '95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957',
      );
    });

    test('RFC 7748 section 6.1 Diffie-Hellman', () {
      final a = _hex('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');
      final b = _hex('5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final nine = List<int>.filled(32, 0)..[0] = 9;
      final aPub = WgKeys.x25519(a, nine);
      final bPub = WgKeys.x25519(b, nine);
      expect(_toHex(aPub), '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a');
      expect(_toHex(bPub), 'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f');
      expect(_toHex(WgKeys.x25519(a, bPub)), '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742');
      expect(_toHex(WgKeys.x25519(b, aPub)), '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742');
    });

    test('matches `xray wg -i`', () {
      expect(WgKeys.publicKeyOf('2NjyCg7xPX6wQqv5AS+ToNFOwWn3is314JJy7eS/UU0='),
          'JWKMBaYk40MwE8T8MToNGAXb0R/15AJx90mEnCOaTmU=');
    });

    test('generated keys are clamped and valid, and Xray derives the same public key', () async {
      final k = WgKeys.generate();
      final raw = base64.decode(k.privateKey);
      expect(raw.length, 32);
      expect(raw[0] & 7, 0);
      expect(raw[31] & 0x80, 0);
      expect(raw[31] & 0x40, 0x40);
      expect(ShareLinkParser.isWireGuardKey(k.publicKey), isTrue);
      if (_xray == null) return;
      final r = await Process.run(_xray!, ['wg', '-i', k.privateKey]);
      expect('${r.stdout}', contains(k.publicKey));
    });
  });

  group('pairing', () {
    late PairingServer server;
    final paired = <String>[];
    final hostId = WgKeys.generate().publicKey;

    setUp(() async {
      paired.clear();
      server = PairingServer(
        port: 0,
        onPaired: (name, pub) async {
          paired.add('$name|$pub');
          return PairingGrant(hostId: hostId, hostName: 'Host', address: '10.250.77.2', port: 51820);
        },
      );
      await server.open();
    });

    tearDown(() => server.close());

    test('the right code pairs, sends the key over, and is used up', () async {
      final keys = WgKeys.generate();
      final code = server.code;
      final grant = await PairingClient(port: server.boundPort)
          .pair(InternetAddress.loopbackIPv4, code, name: 'Laptop', publicKey: keys.publicKey);
      expect(grant.hostId, hostId);
      expect(grant.address, '10.250.77.2');
      expect(grant.port, 51820);
      expect(paired, ['Laptop|${keys.publicKey}']);
      expect(server.code, isNot(code));
    });

    test('a wrong code is refused with the tries left, and five change the code', () async {
      final code = server.code;
      final wrong = code == '000000' ? '111111' : '000000';
      final client = PairingClient(port: server.boundPort);
      for (var i = 1; i <= PairingServer.maxAttempts; i++) {
        await expectLater(
          client.pair(InternetAddress.loopbackIPv4, wrong, name: 'X', publicKey: WgKeys.generate().publicKey),
          throwsA(isA<PairingException>()),
        );
      }
      expect(paired, isEmpty);
      expect(server.code, isNot(code));
    });

    test('only local addresses may pair or discover', () {
      expect(isLocalPeer(InternetAddress('192.168.43.5')), isTrue);
      expect(isLocalPeer(InternetAddress('10.0.2.2')), isTrue);
      expect(isLocalPeer(InternetAddress('127.0.0.1')), isTrue);
      expect(isLocalPeer(InternetAddress('169.254.3.4')), isTrue);
      expect(isLocalPeer(InternetAddress('fd00::1')), isTrue);
      expect(isLocalPeer(InternetAddress('8.8.8.8')), isFalse);
      expect(isLocalPeer(InternetAddress('100.64.1.1')), isFalse);
      expect(isLocalPeer(InternetAddress('2a01:4f8::1')), isFalse);
    });
  });

  group('discovery', () {
    test('answers its own id always, and anyone only while pairing', () async {
      final responder = ShareResponder(hostId: 'ID1', name: 'Host', port: 51999, discoveryPort: 0);
      await responder.start();
      final finder = ShareFinder(discoveryPort: responder.boundPort);
      final targets = [InternetAddress.loopbackIPv4];
      try {
        final byId = await finder.find(hostId: 'ID1', targets: targets);
        expect(byId.map((f) => (f.hostId, f.port, f.name)), contains(('ID1', 51999, 'Host')));
        expect(await finder.find(targets: targets), isEmpty);
        expect(await finder.find(hostId: 'OTHER', targets: targets), isEmpty);
        responder.pairing = true;
        final any = await finder.find(targets: targets);
        expect(any.any((f) => f.hostId == 'ID1' && f.pairing), isTrue);
      } finally {
        responder.stop();
      }
    });
  });

  group('configs', () {
    final host = WgKeys.generate();
    final device = WgKeys.generate();
    final spec = ShareServerSpec(privateKey: host.privateKey, port: 51820, peers: [
      SharedDevice(name: 'Phone', publicKey: device.publicKey, address: '10.250.77.2', addedAt: 0),
    ]);
    const entry = (port: 23456, user: 'share', pass: 'secret');

    test('share cores: into the VPN while it\'s on; nowhere or this device\'s line while off', () {
      final irnet = ShareConfig.cores(spec, route: ShareRoute.irnet, entry: entry);
      Map<String, dynamic> out(Map<String, dynamic> c) =>
          (c['outbounds'] as List).cast<Map<String, dynamic>>().firstWhere((o) => o['tag'] == 'out');
      expect(out(irnet.vpnOn)['protocol'], 'socks');
      expect(jsonEncode(out(irnet.vpnOn)), contains('"port":23456'));
      expect(out(irnet.vpnOff)['protocol'], 'blackhole');
      final device = ShareConfig.cores(spec, route: ShareRoute.device, entry: entry);
      expect(out(device.vpnOn)['protocol'], 'socks');
      expect(out(device.vpnOff)['protocol'], 'freedom');
      // This device's own networks first, always.
      final rules = (irnet.vpnOn['routing'] as Map)['rules'] as List;
      expect(rules.first['outboundTag'], 'block');
      expect(rules.first['ip'], contains('192.168.0.0/16'));
      final wg = (irnet.vpnOn['inbounds'] as List).first as Map;
      expect(wg['protocol'], 'wireguard');
      expect(wg['sniffing'], isNull);
      expect(jsonEncode(wg), contains('10.250.77.2/32'));
    });

    test('VPN configs carry the entry, routed straight to the VPN before any rule', () {
      final p = ShareLinkParser.parse('vless://11111111-2222-3333-4444-555555555555@example.com:443?security=tls'
          '&type=tcp&sni=example.com#Server');
      final rules = PassThroughRules.compile(['geoip:ir', 'example.ir'], const []);
      for (final config in [
        XrayConfigBuilder.connection(p, socksPort: 10808, httpPort: 10809, rules: rules, shareEntry: entry),
        XrayConfigBuilder.tunnel(p, httpPort: 10809, os: 'macos', rules: rules, shareEntry: entry),
        XrayConfigBuilder.androidTunnel(p, socksPort: 10808, httpPort: 10809, rules: rules, shareEntry: entry),
      ]) {
        final inbounds = (config['inbounds'] as List).cast<Map<String, dynamic>>();
        final share = inbounds.firstWhere((i) => i['tag'] == ShareConfig.entryTag);
        expect(share['listen'], '127.0.0.1');
        expect((share['settings'] as Map)['auth'], 'password');
        // The plain SOCKS inbound (tun2socks's, where there is one) comes first.
        final plain = inbounds.indexWhere((i) => i['protocol'] == 'socks' && i['tag'] != ShareConfig.entryTag);
        if (plain >= 0) expect(plain, lessThan(inbounds.indexOf(share)));
        final rulesOut = ((config['routing'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
        final firstEntryRule = rulesOut.indexWhere((r) => (r['inboundTag'] as List?)?.contains('share-in') == true);
        expect(firstEntryRule, 0);
        expect(rulesOut[0]['outboundTag'], 'block');
        expect(rulesOut[1]['outboundTag'], 'proxy');
      }
      // Without sharing set up, nothing changes.
      final plain = XrayConfigBuilder.connection(p, socksPort: 10808, httpPort: 10809);
      expect(jsonEncode(plain), isNot(contains('share-in')));
    });

    test('only these apps: chosen apps to the VPN, the rest of the apps direct', () {
      final p = ShareLinkParser.parse('vless://11111111-2222-3333-4444-555555555555@example.com:443?security=tls'
          '&type=tcp&sni=example.com#Server');
      final config = XrayConfigBuilder.tunnel(p, httpPort: 10809, os: 'macos', onlyApps: ['/Applications/Telegram.app/']);
      final rules = ((config['routing'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
      final only = rules.indexWhere((r) => r['process'] != null);
      expect(rules[only]['outboundTag'], 'proxy');
      expect(rules[only + 1], {'inboundTag': ['tun'], 'outboundTag': 'direct'});
      // IRNet's own HTTP inbound isn't caught by the catch-all.
      expect(rules.where((r) => (r['inboundTag'] as List?)?.contains('http') == true && r['outboundTag'] == 'direct'),
          isEmpty);
    });

    test('Xray v26 accepts every config', () async {
      if (_xray == null) return markTestSkipped('No Xray core in third_party/xray/macos');
      final p = ShareLinkParser.parse('vless://11111111-2222-3333-4444-555555555555@example.com:443?security=tls'
          '&type=tcp&sni=example.com#Server');
      for (final route in ShareRoute.values) {
        final c = ShareConfig.cores(spec, route: route, entry: entry);
        expect(await _xrayRejects(c.vpnOn), isNull);
        expect(await _xrayRejects(c.vpnOff), isNull);
      }
      expect(
          await _xrayRejects(XrayConfigBuilder.connection(p,
              socksPort: 10808, httpPort: 10809, shareEntry: entry, onlyApps: ['Telegram'])),
          isNull);
      expect(
          await _xrayRejects(XrayConfigBuilder.androidTunnel(p,
              socksPort: 10808, httpPort: 10809, shareEntry: entry, onlyAppIds: ['10123'])),
          isNull);
    });
  });

  group('links', () {
    test('a pairing\'s link keeps the share id, and its endpoint can move', () {
      final keys = WgKeys.generate();
      final host = WgKeys.generate();
      final link = ShareConfig.clientLink(
        privateKey: keys.privateKey,
        hostId: host.publicKey,
        hostName: 'Galaxy S25',
        address: '10.250.77.3',
        endpointHost: '192.168.43.1',
        port: 51820,
        hotspot: true,
      );
      expect(ShareConfig.isShareLink(link), isTrue);
      final p = ShareLinkParser.parse(link);
      expect(p.protocol, V2rayProtocol.wireguard);
      expect(p.name, 'Shared from Galaxy S25');
      expect(p.address, '192.168.43.1');
      expect(p.share?.hostId, host.publicKey);
      expect(p.share?.hotspot, isTrue);
      final moved = p.withAddress('192.168.50.1', port: 51825);
      expect((moved.id, moved.address, moved.port), (p.id, '192.168.50.1', 51825));
      expect(moved.share?.hostId, host.publicKey);
      // The stored link re-parses to the same config (V2rayStore keeps links).
      expect(ShareLinkParser.parse(p.link).id, p.id);
    });

    test('the QR config is a standard WireGuard file IRNet also reads back', () {
      final keys = WgKeys.generate();
      final host = WgKeys.generate();
      final conf = ShareConfig.clientConf(
        privateKey: keys.privateKey,
        hostId: host.publicKey,
        hostName: 'Mac',
        address: '10.250.77.4',
        endpointHost: '192.168.2.1',
        port: 51820,
        hotspot: false,
      );
      expect(conf, contains('AllowedIPs = 0.0.0.0/0, ::/0'));
      expect(conf, contains('Endpoint = 192.168.2.1:51820'));
      final parsed = ShareLinkParser.parseText(conf);
      expect(parsed.profiles, hasLength(1));
      expect(parsed.profiles.first.share?.hostId, host.publicKey);
      expect(parsed.profiles.first.share?.hotspot, isFalse);
    });
  });

  group('invites', () {
    final id = WgKeys.generate().publicKey;

    test('a QR code\'s link carries the code, the share and where to reach it, and reads back', () {
      final invite = ShareInvite(
          code: '042917', hostId: id, hostName: 'Sara’s phone & tablet', addresses: ['192.168.43.1', '10.0.0.7'], port: 40001);
      final uri = invite.toUri();
      expect(uri, startsWith('irnet://share?'));
      final back = ShareInvite.parse('  $uri\n')!;
      expect(back.code, '042917');
      expect(back.hostId, id);
      expect(back.hostName, 'Sara’s phone & tablet');
      expect(back.addresses, ['192.168.43.1', '10.0.0.7']);
      expect(back.port, 40001);
      // The usual port and no name or addresses: left out, read as such.
      final plain = ShareInvite(code: '123456', hostId: id);
      expect(plain.toUri(), isNot(contains('p=')));
      final back2 = ShareInvite.parse(plain.toUri())!;
      expect(back2.port, ShareNet.pairPort);
      expect(back2.hostName, '');
      expect(back2.addresses, isEmpty);
    });

    test('anything else isn\'t one', () {
      final good = Uri.parse(ShareInvite(code: '123456', hostId: id).toUri());
      String withQuery(Map<String, String> q) => good.replace(queryParameters: {...good.queryParameters, ...q}).toString();
      expect(ShareInvite.parse(good.toString()), isNotNull);
      for (final text in [
        '',
        '123456',
        'vless://x@example.com:443#a',
        good.replace(scheme: 'https').toString(),
        good.replace(host: 'join').toString(),
        withQuery({'c': '12345'}),
        withQuery({'c': '12345a'}),
        withQuery({'id': 'not-a-key'}),
        withQuery({'id': base64.encode(List.filled(16, 1))}),
        withQuery({'p': '0'}),
        withQuery({'p': '70000'}),
      ]) {
        expect(ShareInvite.parse(text), isNull, reason: text);
      }
      // Only IPv4 addresses are kept, and a long name is cut short.
      final odd = ShareInvite.parse(withQuery({'a': 'fe80::1,300.1.1.1,abc,192.168.1.20', 'n': 'x' * 200}))!;
      expect(odd.addresses, ['192.168.1.20']);
      expect(odd.hostName, hasLength(48));
      expect(odd.hostName, endsWith('…'));
    });
  });

  group('settings', () {
    test('round-trip, with the entry, and tunnel addresses handed out in order', () {
      var s = ShareSettings.fresh().copyWith(
        enabled: true,
        route: ShareRoute.device,
        entry: (port: 34567, user: 'share', pass: 'p'),
        devices: [
          const SharedDevice(name: 'A', publicKey: 'a', address: '10.250.77.2', addedAt: 1),
          const SharedDevice(name: 'B', publicKey: 'b', address: '10.250.77.4', addedAt: 2),
        ],
      );
      expect(s.nextAddress(), '10.250.77.3');
      final back = ShareSettings.fromJson(jsonDecode(jsonEncode(s.toJson())))!;
      expect(back.enabled, isTrue);
      expect(back.route, ShareRoute.device);
      expect(back.entry, (port: 34567, user: 'share', pass: 'p'));
      expect(back.devices.map((d) => d.address), ['10.250.77.2', '10.250.77.4']);
      expect(back.publicKey, s.publicKey);
      s = s.copyWith(devices: const []);
      expect(s.nextAddress(), '10.250.77.2');
      expect(ShareSettings.fromJson({'key': 'not a key'}), isNull);
    });

    test('only-these-apps picks one list', () {
      List<List<String>> lists(V2raySettings s) => [s.appLists.skip, s.appLists.only];
      const s = V2raySettings(bypassApps: ['a'], onlyApps: ['b']);
      expect(lists(s), [['a'], <String>[]]);
      expect(lists(s.copyWith(appsOnly: true)), [<String>[], ['b']]);
      // "Only", with none chosen yet: every app uses the VPN, as the card
      // says, the ones that skip it in the other mode too.
      expect(lists(const V2raySettings(appsOnly: true, bypassApps: ['a'])), [<String>[], <String>[]]);
      final back = V2raySettings.fromJson(jsonDecode(jsonEncode(s.copyWith(appsOnly: true).toJson())));
      expect(back.appsOnly, isTrue);
      expect(back.onlyApps, ['b']);
    });
  });

  group('desktop host', () {
    test('the share core carries a WireGuard client into the VPN entry, never to local addresses', () async {
      if (_xray == null || Platform.isWindows) return markTestSkipped('No Xray core in third_party/xray/macos');
      TestWidgetsFlutterBinding.ensureInitialized();
      final work = await Directory.systemTemp.createTemp('irnet-share-host');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), (_) async => work.path);
      Future<int> freePort({bool udp = false}) async {
        if (udp) {
          final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
          final port = s.port;
          s.close();
          return port;
        }
        final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = s.port;
        await s.close();
        return port;
      }

      // What a site would answer; the entry sends every connection here.
      final site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      site.listen((r) => r
        ..response.contentLength = 23
        ..response.write('hello through the share')
        ..response.close());
      // Stands in for IRNet's VPN core: its password-protected entry.
      final entry = (port: await freePort(), user: 'share', pass: '0123456789abcdef01234567');
      File('${work.path}/vpn.json').writeAsStringSync(jsonEncode({
        'log': {'loglevel': 'warning'},
        'inbounds': [ShareConfig.entryInbound(entry)],
        'outbounds': [
          {
            'protocol': 'freedom',
            'settings': {'redirect': '127.0.0.1:${site.port}'},
          }
        ],
      }));
      final core = await Process.start(_xray!, ['run', '-c', '${work.path}/vpn.json']);

      // The sharing device, with one paired phone.
      final hostKeys = WgKeys.generate();
      final phone = WgKeys.generate();
      final wgPort = await freePort(udp: true);
      final spec = ShareServerSpec(privateKey: hostKeys.privateKey, port: wgPort, peers: [
        SharedDevice(name: 'Phone', publicKey: phone.publicKey, address: '10.250.77.2', addedAt: 0),
      ]);
      final cores = ShareConfig.cores(spec, route: ShareRoute.irnet, entry: entry);
      ShareRunSpec run({required bool vpnOn}) => ShareRunSpec(
          configOn: jsonEncode(cores.vpnOn),
          configOff: jsonEncode(cores.vpnOff),
          vpnOn: vpnOn,
          hostId: hostKeys.publicKey,
          hostName: 'Mac',
          port: wgPort,
          title: 't',
          textOn: 'on',
          textOff: 'off');

      // The phone: a WireGuard client with an HTTP proxy in front of it.
      final phoneHttp = await freePort();
      File('${work.path}/phone.json').writeAsStringSync(jsonEncode({
        'log': {'loglevel': 'warning'},
        'inbounds': [
          {'listen': '127.0.0.1', 'port': phoneHttp, 'protocol': 'http'}
        ],
        'outbounds': [
          {
            'protocol': 'wireguard',
            'settings': {
              'secretKey': phone.privateKey,
              'address': ['10.250.77.2/32'],
              'mtu': ShareNet.mtu,
              'noKernelTun': true,
              'peers': [
                {'publicKey': hostKeys.publicKey, 'endpoint': '127.0.0.1:$wgPort', 'keepAlive': 5}
              ],
            },
          }
        ],
      }));
      final client = await Process.start(_xray!, ['run', '-c', '${work.path}/phone.json']);
      // A plain request through the phone's proxy (the test binding fakes
      // HttpClient): the body on a 200, else null.
      Future<String?> get(String url, {int seconds = 8}) async {
        try {
          final socket = await Socket.connect(InternetAddress.loopbackIPv4, phoneHttp);
          final host = Uri.parse(url).authority;
          socket.write('GET $url HTTP/1.1\r\nHost: $host\r\nConnection: close\r\n\r\n');
          final reply = await utf8.decoder.bind(socket).join().timeout(Duration(seconds: seconds));
          socket.destroy();
          if (!reply.startsWith('HTTP/1.1 200')) return null;
          return reply.substring(reply.indexOf('\r\n\r\n') + 4);
        } catch (_) {
          return null;
        }
      }

      final host = DesktopShareHost(ProcessXrayRunner(File(_xray!).absolute.path));
      try {
        await host.run(run(vpnOn: true));
        expect((await host.status()).running, isTrue);
        // A public address goes to the VPN's entry (which answers locally).
        String? answer;
        for (var i = 0; i < 5 && answer == null; i++) {
          answer = await get('http://93.184.215.14/');
        }
        expect(answer, 'hello through the share');
        // This computer and its network stay out of reach.
        expect(await get('http://127.0.0.1:${site.port}/', seconds: 3), isNull);
        expect(await get('http://192.168.1.1/', seconds: 3), isNull);
        // IRNet's VPN off: nothing gets through.
        await host.run(run(vpnOn: false));
        expect((await host.status()).vpnOn, isFalse);
        expect(await get('http://93.184.215.14/', seconds: 3), isNull);
        // And on again.
        await host.run(run(vpnOn: true));
        String? again;
        for (var i = 0; i < 5 && again == null; i++) {
          again = await get('http://93.184.215.14/');
        }
        expect(again, 'hello through the share');
        expect(File('${work.path}/v2ray/share-core.pid').existsSync(), isTrue);
      } finally {
        await host.stop();
        client.kill();
        core.kill();
        await site.close(force: true);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await work.delete(recursive: true);
      }
      expect(File('${work.path}/v2ray/share-core.pid').existsSync(), isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('controller', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('turning sharing on makes the entry once and runs both cores; pairing adds the device', () async {
      final host = _FakeHost();
      var connected = true;
      var reconnects = 0;
      final share = ShareController(
        store: V2rayStore(),
        host: host,
        vpnConnected: () => connected,
        reconnectVpn: () async => reconnects++,
        pairPort: 0,
      );
      await share.load();
      expect(share.entry, isNull);
      await share.setEnabled(true);
      expect(share.error, isNull);
      expect(share.enabled, isTrue);
      final entry = share.entry!;
      // The running VPN had no entry yet: it reconnects to get one.
      expect(reconnects, 1);
      expect(host.runs, hasLength(1));
      expect(host.runs.last.vpnOn, isTrue);
      expect(host.runs.last.configOn, contains('"port":${entry.port}'));
      expect(host.runs.last.configOff, contains('blackhole'));
      expect(host.runs.last.hostId, share.settings!.publicKey);

      final code = await share.openPairing();
      expect(host.pairingUntil, isNotNull);
      final keys = WgKeys.generate();
      final grant = await PairingClient(port: share.pairingPort!)
          .pair(InternetAddress.loopbackIPv4, code, name: 'Tablet', publicKey: keys.publicKey);
      expect(grant.address, '10.250.77.2');
      expect(grant.hostName, 'Test phone');
      expect(share.devices.single.publicKey, keys.publicKey);
      expect(host.runs.last.configOn, contains(keys.publicKey));
      expect(share.lastPaired, 'Tablet');
      await share.closePairing();
      expect(host.pairingUntil, isNull);

      // Off and on again: same entry, no reconnect.
      connected = false;
      await share.setEnabled(false);
      expect(host.stops, 1);
      await share.setEnabled(true);
      expect(share.entry, entry);
      expect(reconnects, 1);
      expect(host.runs.last.vpnOn, isFalse);

      // Saved: a new controller reads the same share back.
      final again = ShareController(
          store: V2rayStore(), host: _FakeHost(), vpnConnected: () => false, reconnectVpn: () async {});
      await again.load();
      expect(again.settings!.publicKey, share.settings!.publicKey);
      expect(again.devices.single.name, 'Tablet');
      share.dispose();
      again.dispose();
    });

    test('pairing again from the same device keeps its one entry and address', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      // The joining phone's own storage, kept across its two pairings.
      final phone = _MemStore();
      Future<V2rayProfile> join() async {
        final code = await sharing.openPairing();
        final c = ShareController(
            store: phone,
            host: _FakeHost(),
            vpnConnected: () => false,
            reconnectVpn: () async {},
            links: _NoLinks(),
            pairingClient: PairingClient(port: sharing.pairingPort!));
        final link = await c.pair(code, address: '127.0.0.1');
        await sharing.closePairing();
        c.dispose();
        return ShareLinkParser.parse(link);
      }

      final first = await join();
      final second = await join();
      expect(sharing.devices, hasLength(1));
      expect(sharing.devices.single.name, 'Test phone');
      expect(second.share?.hostId, sharing.settings!.publicKey);
      expect(second.wireguard!.addresses, first.wireguard!.addresses);
      expect(second.credential, first.credential);
      // It joins with its own sharing key, saved the first time; its own
      // sharing stays off.
      final saved = ShareSettings.fromJson(phone.share)!;
      expect(sharing.devices.single.publicKey, saved.publicKey);
      expect(saved.enabled, isFalse);
      sharing.dispose();
    });

    test('the notification says what shared devices get', () async {
      final host = _FakeHost();
      final share = ShareController(
          store: _MemStore(), host: host, vpnConnected: () => false, reconnectVpn: () async {}, pairPort: 0);
      await share.load();
      await share.setEnabled(true);
      expect(host.runs.last.textOn, 'Add a device in IRNet to share with it');
      expect(host.runs.last.textOff, 'Add a device in IRNet to share with it');
      await share.setRoute(ShareRoute.device);
      expect(host.runs.last.textOff, 'Add a device in IRNet to share with it');
      await share.makeQr(
          deviceName: 'iPhone', endpoint: const ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true));
      expect(host.runs.last.textOn, endsWith('1 device can use IRNet\'s VPN through this computer'));
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so your device uses this computer\'s normal internet');
      await share.makeQr(
          deviceName: 'iPad', endpoint: const ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true));
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so your 2 devices use this computer\'s normal internet');
      await share.setRoute(ShareRoute.irnet);
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so your 2 devices are offline');
      share.dispose();
    });

    test('a host that doesn\'t follow the VPN is told when it comes up or goes down', () async {
      final host = _FakeHost();
      var connected = false;
      final share = ShareController(
          store: _MemStore(), host: host, vpnConnected: () => connected, reconnectVpn: () async {}, pairPort: 0);
      await share.load();
      await share.setEnabled(true);
      expect(host.runs.last.vpnOn, isFalse);
      connected = true;
      await share.onVpnChanged();
      expect(host.runs.last.vpnOn, isTrue);
      connected = false;
      await share.onVpnChanged();
      expect(host.runs.last.vpnOn, isFalse);
      // Sharing off: nothing to tell.
      await share.setEnabled(false);
      final runs = host.runs.length;
      connected = true;
      await share.onVpnChanged();
      expect(host.runs, hasLength(runs));
      share.dispose();
    });

    test('a QR config pairs a device for the WireGuard app', () async {
      final share = ShareController(
          store: V2rayStore(), host: _FakeHost(), vpnConnected: () => false, reconnectVpn: () async {});
      await share.load();
      await share.setEnabled(true);
      final qr = await share.makeQr(
          deviceName: 'iPhone', endpoint: const ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true));
      expect(qr.conf, contains('Endpoint = 192.168.43.1:${share.settings!.port}'));
      expect(qr.conf, contains('# IRNet share = ${share.settings!.publicKey} hotspot'));
      expect(share.devices.single.name, 'iPhone');
      share.dispose();
    });

    test('a QR code shows only while the code does, and carries it', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      expect(sharing.invite(const [_wifi]), isNull);
      final code = await sharing.openPairing();
      final invite = ShareInvite.parse(sharing.invite(const [_wifi])!.toUri())!;
      expect(invite.code, code);
      expect(invite.hostId, sharing.settings!.publicKey);
      expect(invite.hostName, 'Test phone');
      expect(invite.addresses, ['127.0.0.1']);
      expect(invite.port, sharing.pairingPort);
      await sharing.closePairing();
      expect(sharing.invite(const [_wifi]), isNull);
      sharing.dispose();
    });

    test('a scanned QR code pairs at its address and port, and only with its own device', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      await sharing.openPairing();
      final phone = _MemStore();
      final client = _PickyClient();
      final finder = _FakeFinder(const []);
      final joining = ShareController(
          store: phone,
          host: _FakeHost(),
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: finder,
          pairingClient: client);
      // The code typed is ignored: the QR code's is used.
      final link = await joining.pair('', invite: sharing.invite(const [_wifi]));
      final profile = ShareLinkParser.parse(link);
      expect(profile.share?.hostId, sharing.settings!.publicKey);
      expect(profile.address, '127.0.0.1');
      expect(phone.seen, {sharing.settings!.publicKey: '127.0.0.1'});
      expect(client.tried, ['127.0.0.1']);
      expect(finder.asked, isEmpty);
      expect(sharing.devices, hasLength(1));

      // A QR code from another share, though the code matches: refused.
      final other = ShareInvite(
          code: sharing.code!, hostId: WgKeys.generate().publicKey, addresses: ['127.0.0.1'], port: sharing.pairingPort!);
      await expectLater(
          joining.pair('', invite: other),
          throwsA(isA<PairingException>()
              .having((e) => e.message, 'message', 'That isn\'t the device whose QR code you scanned.')));
      joining.dispose();
      sharing.dispose();
    });

    test('when its addresses don\'t answer, a QR code\'s device is looked for on this network', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      await sharing.openPairing();
      final id = sharing.settings!.publicKey;
      final client = _PickyClient(dead: {'10.9.9.9'});
      final finder = _FakeFinder([
        // Another share showing a code here isn't tried.
        FoundShare(
            address: InternetAddress('10.8.8.8'), hostId: WgKeys.generate().publicKey, name: 'Other', port: 1, pairing: true),
        FoundShare(address: InternetAddress.loopbackIPv4, hostId: id, name: 'Test phone', port: 1, pairing: true),
      ]);
      final joining = ShareController(
          store: _MemStore(),
          host: _FakeHost(),
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: finder,
          pairingClient: client);
      final invite = ShareInvite(code: sharing.code!, hostId: id, addresses: ['10.9.9.9'], port: sharing.pairingPort!);
      final link = await joining.pair('', invite: invite);
      expect(ShareLinkParser.parse(link).address, '127.0.0.1');
      expect(finder.asked, [id]);
      expect(client.tried, ['10.9.9.9', '127.0.0.1']);
      joining.dispose();
      sharing.dispose();
    });

    test('a QR code its device refuses isn\'t tried at its other addresses', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      final code = await sharing.openPairing();
      final client = _PickyClient();
      final finder = _FakeFinder(const []);
      final joining = ShareController(
          store: _MemStore(),
          host: _FakeHost(),
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: finder,
          pairingClient: client);
      // An old QR code: the code on the device has changed since.
      final stale = ShareInvite(
          code: code == '111111' ? '222222' : '111111',
          hostId: sharing.settings!.publicKey,
          addresses: ['127.0.0.1', '10.9.9.9'],
          port: sharing.pairingPort!);
      await expectLater(joining.pair('', invite: stale),
          throwsA(isA<PairingException>().having((e) => e.unreachable, 'unreachable', isFalse)));
      expect(client.tried, ['127.0.0.1']);
      expect(finder.asked, isEmpty);
      expect(sharing.devices, isEmpty);
      joining.dispose();
      sharing.dispose();
    });

    test('joining a share adds its config and switches the VPN over to it', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _FakeHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      await sharing.openPairing();
      final id = sharing.settings!.publicKey;
      final tmp = await Directory.systemTemp.createTemp('irnet_join');
      final engine = FakeEngine(tmp);
      final bloc = V2rayBloc(
        engine: engine,
        waitForNetwork: () async {},
        share: ShareController(
          store: _MemStore(),
          host: _FakeHost(),
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          // Where the shared VPN is found when connecting.
          finder: _FakeFinder([
            FoundShare(address: InternetAddress('192.168.43.1'), hostId: id, name: 'Test phone', port: 51820, pairing: false),
          ]),
          // A loopback endpoint would read as a provider's note, not a server.
          pairingClient: _PickyClient(lan: '192.168.43.1'),
        ),
      );
      try {
        await bloc.initialize();
        await bloc.importText('trojan://pw@t.example.com:443#T');
        await bloc.connect();
        expect(engine.connects.single.profiles.single.name, 'T');

        final invite = sharing.invite(const [
          ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true),
        ])!;
        final added = await bloc.joinShare(invite.code, invite: invite);
        expect(added.name, 'Shared from Test phone');
        bool switched(V2rayState s) => s.connection.isConnected && s.connection.profileId == added.id;
        if (!switched(bloc.value)) await bloc.state.firstWhere(switched).timeout(const Duration(seconds: 5));
        expect(bloc.value.selectedId, added.id);
        final used = engine.connects.last.profiles.single;
        expect(used.share?.hostId, id);
        expect(used.address, '192.168.43.1');
        expect(used.port, 51820);
        expect(engine.connects, hasLength(2));
      } finally {
        await bloc.dispose();
        await tmp.delete(recursive: true);
        sharing.dispose();
      }
    });
  });
}
