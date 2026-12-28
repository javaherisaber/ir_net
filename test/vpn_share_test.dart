import 'dart:async';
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

/// The hotspot IRNet turned on on a sharing phone (Android picks its name
/// and password).
const _hotspotWifi = ShareWifi(ssid: 'AndroidShare_5521', pass: 'q7w8e9r0t1');

/// Android's host as far as IRNet's own hotspot goes: it turns one on while
/// sharing ([hotspotOnRun]), and joins another phone's to pair.
class _AndroidHost extends _FakeHost {
  final _changes = StreamController<ShareHostStatus>.broadcast(sync: true);

  /// What IRNet's hotspot does whenever sharing runs.
  ShareHotspotStatus hotspotOnRun = const ShareHotspotStatus(state: 'on', wifi: _hotspotWifi);

  /// The permission, and what it becomes once asked for ([onRequest]).
  HotspotAccess access = const HotspotAccess(permission: 'granted');
  HotspotAccess? onRequest;

  /// Each check, and whether it asked.
  final requests = <bool>[];
  int appSettingsOpened = 0;

  WifiJoin joinAnswer = const WifiJoin(joined: true, addresses: ['192.168.43.20/24'], gateway: '192.168.43.1');
  final joins = <({ShareWifi wifi, List<String> targets})>[];
  int handovers = 0;
  void Function()? onHandOver;

  /// Each release, and whether it forgot the network.
  final releases = <bool>[];

  @override
  bool get ownHotspot => true;

  @override
  bool get canJoinWifi => true;

  @override
  Future<void> run(ShareRunSpec spec) async {
    await super.run(spec);
    report(spec.hotspot ? hotspotOnRun : const ShareHotspotStatus());
  }

  @override
  Future<void> stop() async {
    await super.stop();
    _changes.add(current);
  }

  /// The share service tells what the hotspot does now.
  void report(ShareHotspotStatus hotspot) {
    current = ShareHostStatus(running: current.running, vpnOn: current.vpnOn, hotspot: hotspot);
    _changes.add(current);
  }

  @override
  Stream<ShareHostStatus> get statusChanges => _changes.stream;

  @override
  Future<HotspotAccess?> hotspotAccess({bool request = false}) async {
    requests.add(request);
    if (request && onRequest != null) access = onRequest!;
    return access;
  }

  @override
  Future<bool> openAppSettings() async {
    appSettingsOpened++;
    return true;
  }

  @override
  Future<WifiJoin> joinWifi(ShareWifi wifi, {List<String> targets = const []}) async {
    joins.add((wifi: wifi, targets: targets));
    return joinAnswer;
  }

  @override
  Future<void> handOverWifi() async {
    handovers++;
    onHandOver?.call();
  }

  @override
  Future<void> releaseWifi({bool forget = true}) async => releases.add(forget);
}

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
        // A find for a share ends as soon as it answers, so a long wait costs
        // nothing here and keeps a busy test machine (CI) from missing it.
        const slow = Duration(seconds: 6);
        final byId = await finder.find(hostId: 'ID1', targets: targets, wait: slow);
        expect(byId.map((f) => (f.hostId, f.port, f.name)), contains(('ID1', 51999, 'Host')));
        expect(await finder.find(targets: targets), isEmpty);
        expect(await finder.find(hostId: 'OTHER', targets: targets), isEmpty);
        responder.pairing = true;
        final any = await finder.find(targets: targets, wait: slow);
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
      // Their IPv6 connections come back from there by the site's name.
      expect(rules[only]['outboundTag'], 'by-name');
      expect(rules[only]['process'], ['/Applications/Telegram.app/']);
      expect(rules[only + 1], {'process': ['/Applications/Telegram.app/'], 'outboundTag': 'proxy'});
      expect(rules[only + 2]['outboundTag'], 'direct-by-name');
      expect(rules[only + 3], {'inboundTag': ['tun'], 'outboundTag': 'direct'});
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
      expect(p.share?.wifi, isNull);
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

    test('a pairing over the sharing phone\'s own hotspot keeps its name and password, for the VPN', () {
      final keys = WgKeys.generate();
      final host = WgKeys.generate();
      for (final wifi in const [
        _hotspotWifi,
        ShareWifi(ssid: 'Sara’s hotspot #2', pass: 'p&ss=w+rd %20?', security: 'wpa3'),
        ShareWifi(ssid: 'Open one', security: 'open'),
      ]) {
        final link = ShareConfig.clientLink(
          privateKey: keys.privateKey,
          hostId: host.publicKey,
          hostName: 'Galaxy J7',
          address: '10.250.77.3',
          endpointHost: '192.168.43.1',
          port: 51820,
          hotspot: true,
          wifi: wifi,
        );
        expect(ShareConfig.isShareLink(link), isTrue);
        final p = ShareLinkParser.parse(link);
        expect(p.share?.wifi, wifi, reason: wifi.ssid);
        expect(p.share?.hotspot, isTrue);
        // Kept in the stored link, and when the endpoint moves.
        expect(ShareLinkParser.parse(p.link).share?.wifi, wifi);
        expect(p.withAddress('192.168.49.1').share?.wifi, wifi);
      }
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

    test('a QR code carries the hotspot IRNet turned on there, which reads back', () {
      final invite = ShareInvite(code: '042917', hostId: id, addresses: ['192.168.43.1'], wifi: _hotspotWifi);
      expect(ShareInvite.parse(invite.toUri())!.wifi, _hotspotWifi);
      expect(invite.toUri(), isNot(contains('ws=')), reason: 'WPA2, the usual kind, is left out');
      for (final wifi in const [
        ShareWifi(ssid: 'S;x,y:"z"', pass: r'p\a;s,s:"w"', security: 'wpa3'),
        ShareWifi(ssid: 'Open one', security: 'open'),
      ]) {
        expect(ShareInvite.parse(ShareInvite(code: '042917', hostId: id, wifi: wifi).toUri())!.wifi, wifi);
      }
      expect(ShareInvite.parse(ShareInvite(code: '042917', hostId: id).toUri())!.wifi, isNull);

      // One no phone could join reads as none; the invite still pairs.
      final good = Uri.parse(invite.toUri());
      ShareInvite? withQuery(Map<String, String> q) =>
          ShareInvite.parse(good.replace(queryParameters: {...good.queryParameters, ...q}).toString());
      for (final q in [
        {'w': ''},
        {'w': 'x' * 33},
        {'wp': 'short'},
        {'wp': 'x' * 64},
      ]) {
        final odd = withQuery(q)!;
        expect(odd.wifi, isNull, reason: '$q');
        expect(odd.code, '042917');
      }
      // An unknown kind is taken for WPA2; an open one drops any password.
      expect(withQuery({'ws': 'wep'})!.wifi?.security, 'wpa2');
      expect(withQuery({'ws': 'open'})!.wifi, const ShareWifi(ssid: 'AndroidShare_5521', security: 'open'));
    });

    test('a device without IRNet joins the hotspot from the standard Wi-Fi QR code', () {
      expect(_hotspotWifi.toQr(), 'WIFI:T:WPA;S:AndroidShare_5521;P:q7w8e9r0t1;;');
      expect(const ShareWifi(ssid: 'a;b,c', pass: r'p:"q"\r', security: 'wpa3').toQr(),
          r'WIFI:T:SAE;S:a\;b\,c;P:p\:\"q\"\\r;;');
      expect(const ShareWifi(ssid: 'Open one', security: 'open').toQr(), 'WIFI:T:nopass;S:Open one;;');
    });
  });

  group('own hotspot', () {
    test('the share service\'s report reads back, and only while sharing', () {
      const on = {'state': 'on', 'ssid': 'AndroidShare_5521', 'pass': 'q7w8e9r0t1', 'security': 'wpa2', 'iface': 'wlan0'};
      final sharing = ShareHostStatus.fromMap({'running': true, 'hotspot': on});
      expect(sharing.hotspot.on, isTrue);
      expect(sharing.hotspot.wifi, _hotspotWifi);
      expect(sharing.hotspot.iface, 'wlan0');
      expect(sharing, ShareHostStatus.fromMap({'running': true, 'hotspot': Map.of(on)}));
      expect(ShareHostStatus.fromMap({'running': false, 'hotspot': on}).hotspot, const ShareHotspotStatus());

      final failed = ShareHostStatus.fromMap({
        'running': true,
        'hotspot': {'state': 'failed', 'reason': 'location'},
      });
      expect((failed.hotspot.state, failed.hotspot.reason, failed.hotspot.wifi), ('failed', 'location', null));
      expect(failed == sharing, isFalse);
      expect(ShareHostStatus.fromMap({'running': true, 'hotspot': {'state': 'starting'}}).hotspot.starting, isTrue);
      // A name no device could join isn't on.
      expect(ShareHostStatus.fromMap({'running': true, 'hotspot': {'state': 'on', 'ssid': ''}}).hotspot.on, isFalse);
    });

    test('it starts once allowed, and with Location on where Android needs that', () {
      expect(const HotspotAccess(permission: 'granted').ready, isTrue);
      expect(const HotspotAccess(permission: 'denied').ready, isFalse);
      expect(const HotspotAccess(permission: 'granted', needsLocation: true, locationOn: false).ready, isFalse);
      expect(const HotspotAccess(permission: 'granted', locationOn: false).ready, isTrue);
      expect(const HotspotAccess(permission: 'granted', supported: false).ready, isFalse);
      final m = HotspotAccess.fromMap({'permission': 'blocked', 'needsLocation': true, 'locationOn': false});
      expect((m.permission, m.supported, m.needsLocation, m.locationOn), ('blocked', true, true, false));
      expect(HotspotAccess.fromMap({}).permission, 'notDetermined');
    });

    test('a joined hotspot reaches its own subnet only', () {
      const j = WifiJoin(joined: true, addresses: ['192.168.43.20/24', 'fe80::1/64'], gateway: '192.168.43.1');
      expect(j.reaches('192.168.43.1'), isTrue);
      expect(j.reaches('192.168.43.254'), isTrue);
      expect(j.reaches('192.168.44.1'), isFalse);
      expect(j.reaches('10.0.0.1'), isFalse);
      expect(j.reaches('not an address'), isFalse);
      expect(const WifiJoin(joined: true, addresses: ['10.1.2.3/8']).reaches('10.200.0.1'), isTrue);
      expect(const WifiJoin(joined: true, addresses: ['10.1.2.3']).reaches('10.1.2.4'), isFalse);
      expect(const WifiJoin.failed('wifi_off').joined, isFalse);
    });

    test('the VPN config says which outbound goes over the sharing phone\'s hotspot', () {
      final host = WgKeys.generate();
      final p = ShareLinkParser.parse(ShareConfig.clientLink(
        privateKey: WgKeys.generate().privateKey,
        hostId: host.publicKey,
        hostName: 'Galaxy J7',
        address: '10.250.77.3',
        endpointHost: '192.168.43.1',
        port: 51820,
        hotspot: true,
        wifi: _hotspotWifi,
      ));
      for (final config in [
        XrayConfigBuilder.connection(p, socksPort: 10808, httpPort: 10809),
        XrayConfigBuilder.androidTunnel(p, socksPort: 10808, httpPort: 10809),
      ]) {
        expect(ShareConfig.markHotspotRelay(config, hostId: WgKeys.generate().publicKey, wifi: _hotspotWifi), isFalse);
        expect(config, isNot(contains(ShareConfig.hotspotRelayKey)));
        expect(ShareConfig.markHotspotRelay(config, hostId: host.publicKey, wifi: _hotspotWifi), isTrue);
        final mark = config[ShareConfig.hotspotRelayKey] as Map;
        final wg = (config['outbounds'] as List).cast<Map>().singleWhere((o) => o['protocol'] == 'wireguard');
        expect(mark, {
          'tag': wg['tag'],
          'ssid': 'AndroidShare_5521',
          'pass': 'q7w8e9r0t1',
          'security': 'wpa2',
        });
        // The relay is on loopback: an interface binding (Xray TUN mode's
        // placeholder) made Xray drop every packet to it ("no such device").
        // The other outbounds keep theirs for the VPN service to set.
        expect(((wg['streamSettings'] as Map?)?['sockopt'] as Map?)?['interface'], isNull);
        if ((config['inbounds'] as List).cast<Map>().any((i) => i['protocol'] == 'tun')) {
          final direct = (config['outbounds'] as List).cast<Map>().singleWhere((o) => o['tag'] == 'direct');
          expect(direct['streamSettings']['sockopt']['interface'], XrayConfigBuilder.unboundInterface);
        }
      }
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

    test('its ports are never ones the system gives to outgoing connections', () async {
      // Any app's connection can hold one of those, and then nothing can
      // listen there ("Address already in use").
      for (final port in [ShareNet.defaultPort, ShareNet.pairPort, ShareNet.discoveryPort]) {
        expect(port, inInclusiveRange(1024, ShareNet.outgoingPorts - 1));
      }
      // Android's share service answers on the port the app asks on.
      expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnShareService.kt').readAsStringSync(),
          contains('const val DISCOVERY_PORT = ${ShareNet.discoveryPort}'));
      // Old hotspot handles are kept by the process, not by one start of
      // sharing: Android closing one turns off the hotspot that runs now.
      final hotspot =
          File('android/app/src/main/kotlin/com/buildtoapp/ir_net/ShareHotspot.kt').readAsStringSync();
      expect(hotspot.indexOf('private val ended'),
          inInclusiveRange(hotspot.indexOf('companion object'), hotspot.indexOf('private val main')));

      ShareController controller(_MemStore store, {Future<void> Function()? reconnect}) => ShareController(
          store: store,
          host: _FakeHost(),
          vpnConnected: () => true,
          reconnectVpn: reconnect ?? () async {},
          pairPort: 0);
      for (var i = 0; i < 20; i++) {
        final share = controller(_MemStore());
        await share.load();
        await share.setEnabled(true);
        expect(share.entry!.port, inInclusiveRange(1024, ShareNet.outgoingPorts - 1));
        share.dispose();
      }

      // Ports saved by an earlier build move when sharing is turned on, and
      // the running VPN is started again with the new entry.
      final store = _MemStore();
      final first = controller(store);
      await first.load();
      await first.setEnabled(true);
      await first.setEnabled(false);
      first.dispose();
      (store.share!['entry'] as Map)['port'] = 45000;
      store.share!['port'] = 51820;
      var reconnects = 0;
      final again = controller(store, reconnect: () async => reconnects++);
      await again.load();
      expect((again.entry!.port, again.settings!.port), (45000, 51820));
      await again.setEnabled(true);
      expect(again.entry!.port, lessThan(ShareNet.outgoingPorts));
      expect(again.settings!.port, lessThan(ShareNet.outgoingPorts));
      expect(reconnects, 1);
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
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so the other device is online as a regular hotspot');
      await share.makeQr(
          deviceName: 'iPad', endpoint: const ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true));
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so other devices are online as a regular hotspot');
      await share.setRoute(ShareRoute.irnet);
      expect(host.runs.last.textOff, 'IRNet\'s VPN is off, so other devices are cut off from the internet');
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

    test('on Android, sharing turns IRNet\'s own hotspot on, and its QR code carries it', () async {
      final host = _AndroidHost()
        ..access = const HotspotAccess(permission: 'notDetermined')
        ..onRequest = const HotspotAccess(permission: 'granted');
      final sharing = ShareController(
          store: _MemStore(), host: host, vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      // Asked for while sharing turns on.
      expect(host.requests, [true]);
      expect(sharing.hotspotAccess?.granted, isTrue);
      expect(host.runs.last.hotspot, isTrue);
      expect(host.runs.last.toJson()['hotspot'], isTrue);
      expect(sharing.hotspot.on, isTrue);
      await sharing.openPairing();
      expect(ShareInvite.parse(sharing.invite(const [_wifi])!.toUri())!.wifi, _hotspotWifi);

      // Off, it's out of the QR code.
      host.report(const ShareHotspotStatus(state: 'failed', reason: 'stopped'));
      expect(sharing.invite(const [_wifi])!.wifi, isNull);
      await sharing.closePairing();

      // A computer runs no hotspot, and asks for nothing.
      final desktop = _FakeHost();
      final computer = ShareController(
          store: _MemStore(), host: desktop, vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await computer.load();
      await computer.setEnabled(true);
      expect(desktop.runs.last.hotspot, isFalse);
      expect(computer.hotspotAccess, isNull);
      computer.dispose();
      sharing.dispose();
    });

    test('IRNet\'s hotspot starts again once what kept it off is fixed, and only then', () async {
      final host = _AndroidHost()
        ..access = const HotspotAccess(permission: 'denied')
        ..hotspotOnRun = const ShareHotspotStatus(state: 'failed', reason: 'permission');
      final sharing = ShareController(
          store: _MemStore(), host: host, vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      expect(sharing.enabled, isTrue, reason: 'sharing goes on without it');
      expect(sharing.hotspot.reason, 'permission');
      final runs = host.runs.length;

      // Still not allowed: nothing to start.
      await sharing.ensureHotspot();
      expect(host.runs, hasLength(runs));
      expect(host.requests.last, isFalse, reason: 'only "Allow" asks');

      // Allowed since, in IRNet's settings.
      host
        ..access = const HotspotAccess(permission: 'granted')
        ..hotspotOnRun = const ShareHotspotStatus(state: 'on', wifi: _hotspotWifi);
      await sharing.ensureHotspot();
      expect(host.runs, hasLength(runs + 1));
      expect(sharing.hotspot.on, isTrue);

      // On: left alone.
      await sharing.ensureHotspot(force: true);
      expect(host.runs, hasLength(runs + 1));

      // Android refused (the phone's own hotspot was on): tried again only
      // when Add a device opens.
      host.report(const ShareHotspotStatus(state: 'failed', reason: 'busy'));
      await sharing.ensureHotspot();
      expect(host.runs, hasLength(runs + 1));
      await sharing.ensureHotspot(force: true);
      expect(host.runs, hasLength(runs + 2));

      // Turned off outside IRNet: on again.
      host.report(const ShareHotspotStatus(state: 'failed', reason: 'stopped'));
      await sharing.ensureHotspot();
      expect(host.runs, hasLength(runs + 3));

      // Sharing off: nothing.
      await sharing.setEnabled(false);
      await sharing.ensureHotspot(force: true);
      expect(host.runs, hasLength(runs + 3));
      sharing.dispose();
    });

    test('"Allow" asks for the hotspot\'s permission, or opens IRNet\'s settings once Android won\'t ask', () async {
      final host = _AndroidHost()
        ..access = const HotspotAccess(permission: 'blocked')
        ..hotspotOnRun = const ShareHotspotStatus(state: 'failed', reason: 'permission');
      final sharing = ShareController(
          store: _MemStore(), host: host, vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      expect(sharing.hotspotAccess?.permission, 'blocked');
      final runs = host.runs.length;
      await sharing.allowHotspot();
      expect(host.appSettingsOpened, 1);
      expect(host.requests, [true], reason: 'asked only when sharing turned on');
      expect(host.runs, hasLength(runs));

      // Not for good: "Allow" asks, and starts it once allowed.
      host
        ..access = const HotspotAccess(permission: 'denied')
        ..onRequest = const HotspotAccess(permission: 'granted')
        ..hotspotOnRun = const ShareHotspotStatus(state: 'on', wifi: _hotspotWifi);
      await sharing.ensureHotspot();
      expect(sharing.hotspotAccess?.permission, 'denied');
      await sharing.allowHotspot();
      expect(host.requests.last, isTrue);
      expect(host.appSettingsOpened, 1);
      expect(host.runs, hasLength(runs + 1));
      expect(sharing.hotspot.on, isTrue);
      sharing.dispose();
    });

    test('a QR code with the sharing phone\'s hotspot joins it, pairs over it, and hands it to the VPN', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _AndroidHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      await sharing.openPairing();
      // The QR code also has an address on another network, which this
      // phone isn't on.
      final invite = sharing.invite(const [
        ShareAddress(address: '10.0.0.7', interface: 'wlan0', label: 'Wi-Fi', hotspot: false),
        ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true),
      ])!;
      expect(invite.wifi, _hotspotWifi);

      final phone = _AndroidHost();
      final client = _PickyClient(lan: '192.168.43.1');
      final finder = _FakeFinder(const []);
      final joining = ShareController(
          store: _MemStore(),
          host: phone,
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: finder,
          pairingClient: client);
      final steps = <ShareJoinStep>[];
      final link = await joining.pair('', invite: invite, onStep: steps.add);
      expect(steps, [ShareJoinStep.joiningWifi, ShareJoinStep.pairing]);
      expect(phone.joins.single.wifi, _hotspotWifi);
      expect(phone.joins.single.targets, ['10.0.0.7', '192.168.43.1']);
      // The joined hotspot's address first.
      expect(client.tried, ['192.168.43.1']);
      final p = ShareLinkParser.parse(link);
      expect(p.address, '192.168.43.1');
      expect(p.share?.hotspot, isTrue);
      expect(p.share?.wifi, _hotspotWifi, reason: 'the VPN joins it too');
      expect(sharing.devices, hasLength(1));
      // Handed to the VPN before that connects: Android serves one request
      // for the hotspot at a time.
      expect(phone.handovers, 1);
      expect(phone.releases, isEmpty);
      await joining.finishJoin(connected: true);
      expect(phone.releases, [false], reason: 'Android 9 keeps the network it saved, for the VPN');
      await joining.finishJoin(connected: true);
      expect(phone.releases, [false]);

      // Connecting doesn't look for the sharing phone: only the VPN, on its
      // hotspot, can reach it.
      expect(await joining.resolve(p), same(p));
      expect(finder.asked, isEmpty);
      joining.dispose();
      sharing.dispose();
    });

    test('a hotspot this phone can\'t join says what to do, and nothing is paired without it', () async {
      final phone = _AndroidHost()..joinAnswer = const WifiJoin.failed('unavailable');
      final client = _PickyClient();
      final joining = ShareController(
          store: _MemStore(),
          host: phone,
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: _FakeFinder(const []),
          pairingClient: client);
      final invite = ShareInvite(
          code: '123456', hostId: WgKeys.generate().publicKey, addresses: ['192.168.43.1'], wifi: _hotspotWifi);
      Matcher says(String message) => throwsA(isA<PairingException>().having((e) => e.message, 'message', message));
      await expectLater(
          joining.pair('', invite: invite),
          says('Couldn\'t join the sharing device\'s hotspot “AndroidShare_5521”. Keep the phones close, scan again, '
              'and tap Connect if Android asks.'));
      phone.joinAnswer = const WifiJoin.failed('wifi_off');
      await expectLater(joining.pair('', invite: invite),
          says('Turn Wi-Fi on, then scan again: IRNet joins the sharing device\'s hotspot over it.'));
      phone.joinAnswer = const WifiJoin.failed('error');
      await expectLater(
          joining.pair('', invite: invite),
          says('Couldn\'t join the sharing device\'s hotspot “AndroidShare_5521”. Join it in Wi-Fi settings '
              '(password: q7w8e9r0t1), then scan again.'));
      expect(client.tried, isEmpty);
      expect(phone.handovers, 0);
      expect(phone.releases, isEmpty);
      joining.dispose();
    });

    test('pairing that fails over the joined hotspot lets it go', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _AndroidHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      final code = await sharing.openPairing();
      final phone = _AndroidHost();
      final joining = ShareController(
          store: _MemStore(),
          host: phone,
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: _FakeFinder(const []),
          pairingClient: _PickyClient(lan: '192.168.43.1'));
      // An old QR code: the code there has changed since.
      final stale = ShareInvite(
          code: code == '111111' ? '222222' : '111111',
          hostId: sharing.settings!.publicKey,
          addresses: ['192.168.43.1'],
          port: sharing.pairingPort!,
          wifi: _hotspotWifi);
      await expectLater(joining.pair('', invite: stale), throwsA(isA<PairingException>()));
      expect(phone.joins, hasLength(1));
      expect(phone.handovers, 0);
      expect(phone.releases, [true]);
      await joining.finishJoin(connected: false);
      expect(phone.releases, [true], reason: 'already let go');
      joining.dispose();
      sharing.dispose();
    });

    test('a computer, which can\'t join the hotspot by itself, is told to join it first', () async {
      final joining = ShareController(
          store: _MemStore(),
          host: _FakeHost(),
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: _FakeFinder(const []),
          pairingClient: _PickyClient(dead: {'192.168.43.1'}));
      final invite = ShareInvite(
          code: '123456', hostId: WgKeys.generate().publicKey, addresses: ['192.168.43.1'], wifi: _hotspotWifi);
      await expectLater(
          joining.pair('', invite: invite),
          throwsA(isA<PairingException>().having((e) => e.message, 'message',
              'Join the sharing device\'s Wi-Fi “AndroidShare_5521” on this device first (password: q7w8e9r0t1), '
              'then scan again.')));
      joining.dispose();
    });

    test('joining over the sharing phone\'s hotspot lets it go to the VPN once that\'s up', () async {
      final sharing = ShareController(
          store: _MemStore(), host: _AndroidHost(), vpnConnected: () => true, reconnectVpn: () async {}, pairPort: 0);
      await sharing.load();
      await sharing.setEnabled(true);
      await sharing.openPairing();
      final phone = _AndroidHost();
      final finder = _FakeFinder(const []);
      final tmp = await Directory.systemTemp.createTemp('irnet_join');
      final engine = FakeEngine(tmp);
      int? connectsAtHandover;
      phone.onHandOver = () => connectsAtHandover = engine.connects.length;
      final bloc = V2rayBloc(
        engine: engine,
        waitForNetwork: () async {},
        share: ShareController(
          store: _MemStore(),
          host: phone,
          vpnConnected: () => false,
          reconnectVpn: () async {},
          links: _NoLinks(),
          finder: finder,
          pairingClient: _PickyClient(lan: '192.168.43.1'),
        ),
      );
      try {
        await bloc.initialize();
        final invite = sharing.invite(const [
          ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true),
        ])!;
        final added = await bloc.joinShare(invite.code, invite: invite);
        expect(added.share?.wifi, _hotspotWifi);
        bool switched(V2rayState s) => s.connection.isConnected && s.connection.profileId == added.id;
        if (!switched(bloc.value)) await bloc.state.firstWhere(switched).timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(connectsAtHandover, 0, reason: 'IRNet lets go of the hotspot before the VPN asks for it');
        expect(phone.releases, [false], reason: 'the VPN holds it now');
        final used = engine.connects.single.profiles.single;
        expect(used.share?.wifi, _hotspotWifi);
        expect((used.address, used.port), ('192.168.43.1', ShareNet.defaultPort));
        expect(finder.asked, isEmpty);
      } finally {
        await bloc.dispose();
        await tmp.delete(recursive: true);
        sharing.dispose();
      }
    });
  });
}
