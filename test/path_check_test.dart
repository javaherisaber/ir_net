// Network quality's "Where it breaks": link parsing per platform, the probes
// tied to Wi-Fi / Ethernet, the hop reports and the verdict, the monitor's
// schedule, and the bloc that puts them together.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/app_database.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/data/path_history.dart';
import 'package:ir_net/data/quality_store.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/utils/path_monitor.dart';
import 'package:ir_net/utils/path_probes.dart';
import 'package:ir_net/utils/physical_link.dart';
import 'package:ir_net/utils/quality_monitor.dart';
import 'package:ir_net/utils/quality_probes.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A UDP socket whose link went away: sending works, then the socket's
/// stream reports the error, as Windows does with "Element not found".
class LostLinkSocket extends Stream<RawSocketEvent> implements RawDatagramSocket {
  final _events = StreamController<RawSocketEvent>();
  bool closed = false;

  @override
  StreamSubscription<RawSocketEvent> listen(void Function(RawSocketEvent event)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      _events.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    scheduleMicrotask(() => _events.addError(const SocketException('Element not found',
        osError: OSError('Element not found', 1168))));
    return buffer.length;
  }

  @override
  void close() {
    closed = true;
    _events.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Replies (or loses, or can't send) by script; counts its calls.
class FakeProber implements RttProber {
  FakeProber(this.script);
  double? Function(int call) script;
  String? unavailable;
  int calls = 0;
  bool closed = false;

  @override
  Future<double?> probe() async {
    final i = calls++;
    if (unavailable != null) throw ProbeUnavailable(unavailable!);
    return script(i);
  }

  @override
  void reset() {}

  @override
  void close() => closed = true;
}

PhysicalLink wifi({
  String address = '192.168.10.29',
  String? gateway = '192.168.11.1',
  bool tunnel = false,
  String? service,
}) =>
    PhysicalLink(
      interface: 'en0',
      index: 15,
      address: InternetAddress(address),
      gateway: gateway == null ? null : InternetAddress(gateway),
      kind: LinkKind.wifi,
      label: 'Wi-Fi',
      tunnelInPath: tunnel,
      tunnelName: tunnel ? 'utun4' : null,
      vpnService: service,
    );

List<PathSample> series(PathProbeKind kind, DateTime now, List<double?> rtts, {Duration every = const Duration(seconds: 2)}) => [
      for (var i = 0; i < rtts.length; i++) PathSample(now.subtract(every * (rtts.length - 1 - i)), kind, rtts[i]),
    ];

const ok = HopReport(HopHealth.ok, rtt: 80, loss: 0, jitter: 2, sent: 30, received: 30);
const weak = HopReport(HopHealth.weak, rtt: 190, loss: 6, jitter: 40, sent: 30, received: 28);
const down = HopReport(HopHealth.down, sent: 10, received: 0);
const routerOk = HopReport(HopHealth.ok, rtt: 3, loss: 0, jitter: 1, sent: 30, received: 30);

void main() {
  // ───────────────────────────── link parsing ─────────────────────────────

  group('macOS', () {
    test('netstat: the default route on Wi-Fi, not the VPN tunnel above it', () {
      const out = '''
Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            link#27            UCSg                utun4
default            192.168.11.1       UGScIg                en0
127                127.0.0.1          UCS                   lo0
''';
      final route = PhysicalLinkReader.parseNetstatDefault(out)!;
      expect(route.interface, 'en0');
      expect(route.gateway!.address, '192.168.11.1');
      expect(PhysicalLinkReader.parseNetstatDefault('default link#27 UCSg utun4\n'), isNull);
      // A hotspot without a router address.
      expect(PhysicalLinkReader.parseNetstatDefault('default link#6 UCS en1\n')!.gateway, isNull);
    });

    test('route get: the interface traffic abroad leaves by', () {
      const out = '''
   route to: one.one.one.one
destination: default
       mask: default
  interface: utun4
      flags: <UP,DONE,CLONING,STATIC>
''';
      expect(PhysicalLinkReader.parseRouteGetInterface(out), 'utun4');
      expect(PhysicalLinkReader.parseRouteGetInterface('nothing'), isNull);
    });

    test('scutil --nc list: connected VPN services, by app and configuration', () {
      const out = '''
Available network connection services in the current set (*=enabled):
* (Connected)      10B08EBE-9A3D VPN (hossin.asaadi.V2Box) "V2BOX"                          [VPN:hossin.asaadi.V2Box]
* (Disconnected)   05F40B9F-8EE2 VPN (com.wireguard.macos) "VS9"                            [VPN:com.wireguard.macos]
* (Connected)      05F40B9F-8EE3 VPN (com.wireguard.macos) "VS23"                           [VPN:com.wireguard.macos]
* (Connected)      20F28069-66A2 PPP --> L2TP       "VS2-L2TP"                       [PPP:L2TP]
* (Connected)      6E2EC678-8CC4 VPN (org.example.unknown) "Office"                    [VPN:org.example.unknown]
''';
      expect(PhysicalLinkReader.parseConnectedVpnServices(out), ['V2Box', 'WireGuard VS23', 'VS2-L2TP', 'Office']);
      expect(PhysicalLinkReader.parseConnectedVpnServices(''), isEmpty);
    });

    test('scutil --proxy: the proxy a VPN app set, if any', () {
      const https = '''
<dictionary> {
  ExceptionsList : <array> {
    0 : 127.0.0.1
  }
  HTTPEnable : 1
  HTTPPort : 1087
  HTTPProxy : 127.0.0.1
  HTTPSEnable : 1
  HTTPSPort : 1087
  HTTPSProxy : 127.0.0.1
}
''';
      expect(PhysicalLinkReader.parseScutilProxy(https), '127.0.0.1:1087');
      expect(PhysicalLinkReader.parseScutilProxy('<dictionary> {\n  SOCKSEnable : 1\n  SOCKSPort : 1080\n  SOCKSProxy : 127.0.0.1\n}'),
          '127.0.0.1:1080');
      expect(PhysicalLinkReader.parseScutilProxy('<dictionary> {\n  ProxyAutoConfigEnable : 1\n}'),
          'automatic configuration');
      expect(PhysicalLinkReader.parseScutilProxy('<dictionary> {\n  HTTPEnable : 0\n  HTTPProxy : 1.2.3.4\n}'), isNull);
    });
  });

  group('Linux', () {
    test('ip route: the default route that isn\'t a tunnel, and where traffic goes', () {
      const out = 'default dev wg0 scope link\n'
          'default via 192.168.1.1 dev wlp2s0 proto dhcp src 192.168.1.20 metric 600\n';
      final route = PhysicalLinkReader.parseIpRouteDefault(out)!;
      expect(route.interface, 'wlp2s0');
      expect(route.gateway!.address, '192.168.1.1');
      expect(PhysicalLinkReader.parseIpRouteGetDevice('1.1.1.1 dev wg0 table 51820 src 10.7.0.2 uid 1000\n    cache'),
          'wg0');
      expect(linkKindOf('wlp2s0'), LinkKind.wifi);
      expect(linkKindOf('enp3s0'), LinkKind.ethernet);
      expect(linkKindOf('rmnet_data0'), LinkKind.mobile);
    });
  });

  group('Windows', () {
    test('picks the Wi-Fi adapter under WireGuard, skipping a disconnected one', () {
      const json = '{"adapters":['
          '{"i":12,"n":"Wi-Fi","d":"Intel(R) Wi-Fi 6 AX201 160MHz","h":true,"m":"Native 802.11","s":"Up"},'
          '{"i":31,"n":"office","d":"WireGuard Tunnel","h":false,"m":"","s":"Up"},'
          '{"i":7,"n":"Ethernet","d":"Realtek PCIe GbE","h":true,"m":"802.3","s":"Disconnected"}],'
          '"routes":[{"i":31,"g":"0.0.0.0","m":5},{"i":7,"g":"10.0.0.1","m":25},{"i":12,"g":"192.168.1.1","m":35}],'
          '"ips":[{"i":12,"a":"169.254.3.4"},{"i":12,"a":"192.168.1.23"},{"i":31,"a":"10.7.0.2"}],'
          '"to":31}';
      final link = PhysicalLinkReader.parseWindowsLink(json)!;
      expect(link.interface, 'Wi-Fi');
      expect(link.index, 12);
      expect(link.address.address, '192.168.1.23');
      expect(link.gateway!.address, '192.168.1.1');
      expect(link.kind, LinkKind.wifi);
      expect(link.tunnelInPath, isTrue);
      expect(link.tunnelName, 'office');
    });

    test('one adapter (PowerShell drops the array) and no tunnel', () {
      const json = '{"adapters":{"i":4,"n":"Ethernet","d":"Intel(R) Ethernet","h":true,"m":"802.3","s":"Up"},'
          '"routes":{"i":4,"g":"192.168.0.1","m":25},"ips":{"i":4,"a":"192.168.0.9"},"to":4}';
      final link = PhysicalLinkReader.parseWindowsLink(json)!;
      expect(link.kind, LinkKind.ethernet);
      expect(link.tunnelInPath, isFalse);
      expect(PhysicalLinkReader.parseWindowsLink('not json'), isNull);
      expect(PhysicalLinkReader.parseWindowsLink('{"adapters":[],"routes":[],"ips":[]}'), isNull);
    });
  });

  test('Android: the network under the VPN', () {
    final link = PhysicalLinkReader.parseAndroidLink({
      'interface': 'wlan0',
      'address': '192.168.1.50',
      'gateway': '192.168.1.1',
      'transport': 'wifi',
      'vpn': true,
      'validated': true,
    })!;
    expect(link.displayName, 'Wi-Fi (wlan0)');
    expect(link.tunnelInPath, isTrue);
    expect(link.validated, isTrue);
    final mobile = PhysicalLinkReader.parseAndroidLink(
        {'interface': 'rmnet_data2', 'address': '10.44.1.2', 'gateway': null, 'transport': 'cellular', 'vpn': false})!;
    expect(mobile.kind, LinkKind.mobile);
    expect(mobile.gateway, isNull);
    expect(PhysicalLinkReader.parseAndroidLink({'interface': 'wlan0'}), isNull);
  });

  test('tunnel names and link identity', () {
    for (final name in ['utun4', 'tun0', 'wg0', 'ppp0', 'ipsec0', 'IRNet', 'tailscale0']) {
      expect(isTunnelInterface(name), isTrue, reason: name);
    }
    for (final name in ['en0', 'wlan0', 'eth0', 'Wi-Fi']) {
      expect(isTunnelInterface(name), isFalse, reason: name);
    }
    expect(wifi().sameRoute(wifi(tunnel: true)), isTrue);
    expect(wifi() == wifi(tunnel: true), isFalse);
    expect(wifi().sameRoute(wifi(address: '192.168.10.30')), isFalse);
    expect(wifi().displayName, 'Wi-Fi (en0)');
  });

  // ───────────────────────────── probes ─────────────────────────────

  test('socket options that tie a socket to the interface, per platform', () {
    final link = wifi();
    final mac = interfaceOption(link, 'macos')!;
    expect(mac.level, RawSocketOption.levelIPv4);
    expect(mac.option, 25);
    expect(ByteData.sublistView(mac.value).getInt32(0, Endian.host), 15);
    final linux = interfaceOption(link, 'android')!;
    expect(linux.level, RawSocketOption.levelSocket);
    expect(linux.option, 25);
    expect(linux.value, [...'en0'.codeUnits, 0]);
    final windows = interfaceOption(link, 'windows')!;
    expect(windows.option, 31);
    expect(windows.value, [0, 0, 0, 15], reason: 'network byte order');
    expect(interfaceOption(link, 'fuchsia'), isNull);
  });

  group('DNS', () {
    Uint8List reply(int id, {int rcode = 0}) {
      final query = buildDnsQuery(id, 'aparat.com');
      final b = BytesBuilder()
        ..add([id >> 8, id & 0xff, 0x81, 0x80 | rcode, 0, 1, 0, 3, 0, 0, 0, 0])
        ..add(query.sublist(12)) // the question
        // CNAME to cdn.aparat.com, then two A records with different TTLs.
        ..add([0xc0, 0x0c, 0, 5, 0, 1, 0, 0, 1, 44, 0, 6, 3, 0x63, 0x64, 0x6e, 0xc0, 0x0c])
        ..add([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 120, 0, 4, 185, 147, 178, 11])
        ..add([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 185, 147, 178, 12]);
      return b.toBytes();
    }

    test('query and reply codec', () {
      final q = buildDnsQuery(0x1234, 'aparat.com');
      expect(q.sublist(0, 12), [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
      expect(q.sublist(12), [6, ...'aparat'.codeUnits, 3, ...'com'.codeUnits, 0, 0, 1, 0, 1]);
      final r = parseDnsReply(reply(0x1234))!;
      expect(r.id, 0x1234);
      expect(r.rcode, 0);
      expect(r.addresses.map((a) => a.address), ['185.147.178.11', '185.147.178.12']);
      expect(r.ttl, 60);
      expect(parseDnsReply(q), isNull, reason: 'a query, not a reply');
      expect(parseDnsReply(Uint8List(5)), isNull);
      final cut = reply(7);
      expect(parseDnsReply(Uint8List.sublistView(cut, 0, cut.length - 6))!.addresses, hasLength(1));
    });

    test('resolver: own queries, cached answers, the next server when one is silent', () async {
      final server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      var answered = 0;
      server.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = server.receive();
        if (d == null) return;
        answered++;
        server.send(reply((d.data[0] << 8) | d.data[1]), d.address, d.port);
      });
      addTearDown(server.close);
      var now = DateTime(2026, 12, 3, 12);
      final resolver = DirectResolver(
        socket: () => RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
        // The first "server" never answers (nothing listens on its port).
        servers: [InternetAddress('127.0.0.2'), InternetAddress.loopbackIPv4],
        port: server.port,
        timeout: const Duration(milliseconds: 300),
        clock: () => now,
      );
      final first = await resolver.lookup('aparat.com');
      expect(first.first.address, '185.147.178.11');
      expect(answered, 1);
      await resolver.lookup('aparat.com');
      expect(answered, 1, reason: 'cached for the TTL (60 s)');
      now = now.add(const Duration(seconds: 61));
      await resolver.lookup('aparat.com');
      expect(answered, 2, reason: 'asks again once the answer is old');
      expect((await resolver.lookup('1.2.3.4')).single.address, '1.2.3.4', reason: 'no query for an address');
      final timed = await resolver.query(InternetAddress.loopbackIPv4, 'aparat.com');
      expect(timed!.ms, greaterThan(0));
    });

    test('resolver: a socket that fails mid-query is no answer, not an unhandled error', () async {
      final sockets = <LostLinkSocket>[];
      final resolver = DirectResolver(
        socket: () async => sockets.last,
        timeout: const Duration(seconds: 5),
      );
      sockets.add(LostLinkSocket());
      final watch = Stopwatch()..start();
      expect(await resolver.query(InternetAddress.loopbackIPv4, 'aparat.com'), isNull);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)), reason: 'no wait for the timeout');
      expect(sockets.last.closed, isTrue);
    });

    test('Iran prober: any reply counts, a silent resolver is skipped next time', () async {
      final server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = server.receive();
        if (d != null) server.send(reply((d.data[0] << 8) | d.data[1], rcode: 3), d.address, d.port);
      });
      addTearDown(server.close);
      final resolver = DirectResolver(
        socket: () => RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
        port: server.port,
        timeout: const Duration(milliseconds: 300),
      );
      final iran = IranProber(resolver, servers: [InternetAddress('127.0.0.2'), InternetAddress.loopbackIPv4]);
      expect(await iran.probe(), isNull);
      expect(await iran.probe(), isNotNull, reason: 'NXDOMAIN is still an answer from inside Iran');
    });
  });

  test('STUN reply: the public address the probes came from', () {
    Uint8List response(int type, List<int> address, {bool xor = true}) {
      final b = Uint8List(32);
      final v = ByteData.sublistView(b);
      v.setUint16(0, 0x0101);
      v.setUint16(2, 12);
      v.setUint32(4, 0x2112A442);
      for (var i = 8; i < 20; i++) {
        b[i] = i;
      }
      v.setUint16(20, type);
      v.setUint16(22, 8);
      b[25] = 1; // IPv4
      v.setUint16(26, 5555 ^ (xor ? 0x2112 : 0));
      for (var k = 0; k < 4; k++) {
        b[28 + k] = address[k] ^ (xor ? b[4 + k] : 0);
      }
      return b;
    }

    expect(stunMappedAddress(response(0x0020, [2, 179, 164, 204]))!.address, '2.179.164.204');
    expect(stunMappedAddress(response(0x0001, [2, 179, 164, 204], xor: false))!.address, '2.179.164.204');
    final notStun = response(0x0020, [1, 2, 3, 4])..[0] = 0;
    expect(stunMappedAddress(notStun), isNull);
  });

  group('router ping', () {
    test('reads the reply in every system\'s words', () {
      expect(parsePingReply('64 bytes from 192.168.11.1: icmp_seq=0 ttl=64 time=4.705 ms\n'), 4.705);
      expect(parsePingReply('64 bytes from 192.168.1.1: icmp_seq=1 ttl=64 time=2.31 ms'), 2.31);
      expect(parsePingReply('Reply from 192.168.1.1: bytes=32 time=3ms TTL=64\r\n'), 3);
      expect(parsePingReply('Reply from 192.168.1.1: bytes=32 time<1ms TTL=64\r\n'), 0.5);
      expect(parsePingReply('Antwort von 192.168.1.1: Bytes=32 Zeit=7ms TTL=64'), 7);
      expect(parsePingReply('Respuesta desde 192.168.1.1: bytes=32 tiempo=12,5ms TTL=64'), 12.5);
      expect(parsePingReply('Reply from 192.168.1.1: bytes=32 TTL=64', elapsedMs: 9), 9);
      expect(parsePingReply('Request timeout for icmp_seq 0\n'), isNull);
      expect(parsePingReply('Reply from 192.168.1.20: Destination host unreachable.'), isNull);
    });

    test('one echo out of the link, per platform', () {
      final link = wifi();
      final gw = link.gateway!;
      const t = Duration(seconds: 1);
      expect(pingCommand('macos', link, gw, t)!.$1, '/sbin/ping');
      expect(pingCommand('macos', link, gw, t)!.$2, ['-n', '-c', '1', '-t', '1', '-b', 'en0', '192.168.11.1']);
      expect(pingCommand('linux', link, gw, t)!.$2, ['-n', '-c', '1', '-W', '1', '-I', 'en0', '192.168.11.1']);
      expect(pingCommand('windows', link, gw, t)!.$2, ['-n', '1', '-w', '1000', '-S', '192.168.10.29', '192.168.11.1']);
      expect(pingCommand('ios', link, gw, t), isNull);
    });

    test('no router: unavailable, not lost', () {
      final pinger = RouterPinger(wifi(gateway: null), ping: (_, __, ___) async => 1);
      expect(pinger.probe, throwsA(isA<ProbeUnavailable>()));
    });
  });

  test('TCP prober: handshake time, the next host after two failures', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listener.listen((s) => s.destroy());
    addTearDown(listener.close);
    final asked = <String>[];
    final prober = TcpConnectProber(
      hosts: const ['a.example', 'b.example'],
      port: listener.port,
      lookup: (host) async {
        asked.add(host);
        if (host == 'a.example') throw const SocketException('No resolver answered');
        return [InternetAddress.loopbackIPv4];
      },
      connect: (address, port, timeout) async {
        final w = Stopwatch()..start();
        final s = await Socket.connect(address, port, timeout: timeout);
        s.destroy();
        return w.elapsedMicroseconds / 1000;
      },
    );
    expect(await prober.probe(), isNull);
    expect(await prober.probe(), isNull);
    expect(await prober.probe(), isNotNull);
    expect(asked, ['a.example', 'a.example', 'b.example']);
  });

  // ───────────────────────────── hop reports ─────────────────────────────

  group('hop reports', () {
    final now = DateTime(2026, 12, 3, 12);

    test('router: fine, slow, silent, down', () {
      HopReport r(List<double?> rtts, {bool answered = true}) => routerReport(series(PathProbeKind.router, now, rtts),
          now: now, hasRouter: true, answered: answered);
      expect(routerReport(const [], now: now, hasRouter: false, answered: false).health, HopHealth.absent);
      expect(r(List.filled(10, 3)).health, HopHealth.ok);
      expect(r(List.filled(10, 3)).rtt, 3);
      expect(r(List.filled(10, 70)).health, HopHealth.weak);
      expect(r([3, 3, 3, 3, 3, 3, null, null, null, null, null, null], answered: true).health, HopHealth.down);
      expect(r(List.filled(6, null), answered: false).health, HopHealth.silent,
          reason: 'never answered: a router that ignores pings');
      expect(r([null, null], answered: false).health, HopHealth.measuring);
      expect(r([3, 3, null, null]).health, isNot(HopHealth.down), reason: 'two misses are not an outage');
      expect(
          routerReport(const [], now: now, hasRouter: true, answered: false, unavailable: 'no ping').health,
          HopHealth.unavailable);
    });

    test('line abroad: UDP and TCP together', () {
      List<PathSample> both(List<double?> udp, List<double?> tcp) => [
            ...series(PathProbeKind.abroadUdp, now, udp),
            ...series(PathProbeKind.abroadTcp, now, tcp, every: const Duration(seconds: 10)),
          ];
      final fine = abroadReport(both(List.filled(20, 84), [80, 81]), now: now);
      expect(fine.health, HopHealth.ok);
      expect(fine.rtt, 84);
      final udpBlocked = abroadReport(both(List.filled(20, null), [80, 82, 81]), now: now);
      expect(udpBlocked.health, HopHealth.ok, reason: 'TCP gets through: the line works');
      expect(udpBlocked.note, contains('UDP'));
      expect(udpBlocked.rtt, 81);
      expect(abroadReport(both(List.filled(20, null), [80, null]), now: now).health, HopHealth.down);
      expect(abroadReport(both(List.filled(20, null), []), now: now).health, HopHealth.measuring,
          reason: 'UDP alone can\'t tell an outage from blocked UDP');
      final lossy = [for (var i = 0; i < 30; i++) i % 10 == 0 ? null : 90.0];
      expect(abroadReport(both(lossy, [90]), now: now).health, HopHealth.weak);
      expect(abroadReport(both([84], []), now: now).health, HopHealth.measuring);
      expect(abroadReport(both([84, null, 84, 84], [80]), now: now).health, HopHealth.measuring,
          reason: 'one loss in five probes proves nothing yet');
      expect(abroadReport(const [], now: now, udpUnavailable: 'x', tcpUnavailable: 'y').health, HopHealth.unavailable);
    });

    test('Iran: the latest answers decide', () {
      HopReport r(List<double?> rtts) =>
          iranReport(series(PathProbeKind.iran, now, rtts, every: const Duration(seconds: 10)), now: now);
      expect(iranReport(const [], now: now).health, HopHealth.measuring);
      expect(r([12]).health, HopHealth.ok);
      expect(r([12]).rtt, 12);
      expect(r([12, null]).health, HopHealth.measuring);
      expect(r([12, null, null]).health, HopHealth.down);
    });

    test('VPN: Network quality\'s own probes', () {
      QualityStats stats({required int sent, required int received, int ticks = 0, int downTicks = 0, double rtt = 120}) {
        final s = QualityStats();
        for (var i = 0; i < sent; i++) {
          if (i < received) {
            s.udp.addReply(rtt, previous: i == 0 ? null : rtt);
          } else {
            s.udp.addLost();
          }
        }
        s.ticks = ticks;
        s.downTicks = downTicks;
        return s;
      }

      expect(vpnReport(stats(sent: 60, received: 60), stats(sent: 4, received: 4, ticks: 4)).health, HopHealth.ok);
      expect(vpnReport(stats(sent: 60, received: 50), stats(sent: 4, received: 4, ticks: 4)).health, HopHealth.weak);
      expect(vpnReport(stats(sent: 60, received: 50), stats(sent: 4, received: 0, ticks: 4, downTicks: 4)).health,
          HopHealth.down);
      expect(vpnReport(stats(sent: 2, received: 2), stats(sent: 2, received: 2, ticks: 2)).health, HopHealth.measuring);
      expect(vpnReport(stats(sent: 12, received: 6, rtt: 890), stats(sent: 4, received: 2, ticks: 4)).health,
          HopHealth.measuring,
          reason: 'looks weak, but the live card doesn\'t grade 12 probes yet');
    });
  });

  // ───────────────────────────── verdicts ─────────────────────────────

  group('verdict', () {
    PathDiagnosis verdict({
      HopReport router = routerOk,
      HopReport abroad = ok,
      HopReport iran = const HopReport(HopHealth.ok, rtt: 12),
      HopReport? vpn,
      bool hasLink = true,
    }) =>
        checkPath(hasLink: hasLink, router: router, abroad: abroad, iran: iran, vpn: vpn, vpnName: 'V2Box')
            .diagnosis;

    test('the VPN is down while the line works', () {
      final d = verdict(vpn: down);
      expect(d.problem, PathProblem.vpn);
      expect(d.blame, PathHop.vpn);
      expect(d.detail, contains('V2Box'));
    });

    test('the line is down: not the VPN', () {
      final d = verdict(abroad: down, iran: down, vpn: down);
      expect(d.problem, PathProblem.line);
      expect(d.blame, PathHop.line);
      expect(d.detail, contains('not the VPN'));
      expect(verdict(abroad: down, iran: down).problem, PathProblem.line);
    });

    test('international access is cut: Iran answers, nothing abroad does', () {
      final d = verdict(abroad: down, vpn: down);
      expect(d.problem, PathProblem.international);
      expect(d.level, PathLevel.bad);
      final viaVpn = verdict(abroad: down, vpn: ok);
      expect(viaVpn.problem, PathProblem.international);
      expect(viaVpn.level, PathLevel.info, reason: 'the VPN still gets out');
    });

    test('the router: down only when nothing flows; silent otherwise', () {
      expect(verdict(router: down, abroad: down, iran: down, vpn: down).problem, PathProblem.local);
      final flows = checkPath(hasLink: true, router: down, abroad: ok, iran: ok, vpn: ok);
      expect(flows.router.health, HopHealth.silent);
      expect(flows.diagnosis.problem, PathProblem.fine);
      const silent = HopReport(HopHealth.silent, sent: 10);
      expect(verdict(router: silent, abroad: down, iran: down, vpn: down).problem, PathProblem.nothingAnswers);
    });

    test('direct probes that fail while the VPN works are the probes\' fault', () {
      final check = checkPath(hasLink: true, router: routerOk, abroad: down, iran: down, vpn: ok);
      expect(check.line.health, HopHealth.unavailable);
      expect(check.diagnosis.problem, PathProblem.cantBypass);
      expect(check.diagnosis.level, PathLevel.info);
    });

    test('weak links: the closest weak hop is blamed', () {
      const routerWeak = HopReport(HopHealth.weak, rtt: 80, loss: 5, sent: 30, received: 28);
      expect(verdict(router: routerWeak, abroad: weak, vpn: weak).problem, PathProblem.localWeak);
      expect(verdict(abroad: weak, vpn: weak).problem, PathProblem.lineWeak);
      final vpnWeak = verdict(vpn: weak);
      expect(vpnWeak.problem, PathProblem.vpnWeak);
      expect(vpnWeak.blame, PathHop.vpn);
      expect(verdict(router: routerWeak).problem, PathProblem.fine, reason: 'a slow-to-ping router alone is no problem');
    });

    test('the VPN is judged by what it adds on top of its line', () {
      // The line under the VPN is jittery already: the VPN adds 18 ms.
      const line = HopReport(HopHealth.ok, rtt: 126, loss: 0, jitter: 48, sent: 36, received: 36);
      const vpn = HopReport(HopHealth.weak, rtt: 157, loss: 0, jitter: 66, sent: 60, received: 60);
      final fromLine = verdict(abroad: line, vpn: vpn);
      expect(fromLine.problem, PathProblem.lineWeak);
      expect(fromLine.blame, PathHop.line);
      expect(fromLine.detail, contains('the VPN adds only 31 ms, 0.0% loss and 18 ms jitter'));
      final check = checkPath(hasLink: true, router: routerOk, abroad: line, iran: ok, vpn: vpn);
      expect(check.line.health, HopHealth.weak, reason: 'to blame, though under its own limits');
      expect(check.vpn!.health, HopHealth.weak, reason: 'the path through it is weak all the same');

      const slow = HopReport(HopHealth.weak, rtt: 310, loss: 0, jitter: 50.5, sent: 60, received: 60);
      final vpnSlow = verdict(abroad: line, vpn: slow);
      expect(vpnSlow.problem, PathProblem.vpnWeak, reason: 'it adds 184 ms, and the delay is what\'s weak');
      expect(vpnSlow.detail, contains('V2Box adds 184 ms'));
      const lossy = HopReport(HopHealth.weak, rtt: 150, loss: 4, jitter: 20, sent: 60, received: 58);
      const lineLossy = HopReport(HopHealth.ok, rtt: 120, loss: 2, jitter: 15, sent: 36, received: 35);
      expect(verdict(abroad: lineLossy, vpn: lossy).problem, PathProblem.lineWeak,
          reason: '2 of its 4% loss come from the line');
      expect(verdict(vpn: lossy).problem, PathProblem.vpnWeak, reason: 'on a clean line, all 4% are the VPN\'s');
      expect(verdict(abroad: HopReport.absent.withHealth(HopHealth.unavailable), vpn: vpn).problem,
          PathProblem.vpnWeak,
          reason: 'no line to compare with');
    });

    test('Wi-Fi or the line: the router\'s share of what makes it weak', () {
      const line = HopReport(HopHealth.weak, rtt: 131, loss: 0, jitter: 58, sent: 36, received: 36);
      HopReport router(double jitter) =>
          HopReport(HopHealth.ok, rtt: 25, loss: 0, jitter: jitter, sent: 30, received: 30);
      expect(verdict(router: router(28), abroad: line).problem, PathProblem.lineWeak, reason: '28 of 58 ms');
      final local = checkPath(hasLink: true, router: router(35), abroad: line, iran: ok);
      expect(local.diagnosis.problem, PathProblem.localWeak, reason: '35 of 58 ms');
      expect(local.router.health, HopHealth.weak, reason: 'to blame, though under its own limits');
      expect(local.diagnosis.detail, contains('much of what the line shows'));

      const lossyLine = HopReport(HopHealth.weak, rtt: 90, loss: 6, jitter: 5, sent: 30, received: 28);
      HopReport lossyRouter(double loss) =>
          HopReport(HopHealth.ok, rtt: 4, loss: loss, jitter: 2, sent: 30, received: 29);
      expect(verdict(router: lossyRouter(4), abroad: lossyLine).problem, PathProblem.localWeak);
      expect(verdict(router: lossyRouter(1), abroad: lossyLine).problem, PathProblem.lineWeak);
    });

    test('a router that answers pings poorly while the line is fine shows fine', () {
      const slowPings = HopReport(HopHealth.weak, rtt: 34, loss: 0, jitter: 43, sent: 18, received: 18);
      final check = checkPath(hasLink: true, router: slowPings, abroad: ok, iran: ok);
      expect(check.diagnosis.title, 'Router and line look fine');
      expect(check.router.health, HopHealth.ok);
      expect(check.router.note, contains('traffic is fine'));
    });

    test('a weak hop stays weak until clearly under the limits', () {
      HopReport line(double jitter) => HopReport(jitter > 50 ? HopHealth.weak : HopHealth.ok,
          rtt: 120, loss: 0, jitter: jitter, sent: 36, received: 36);
      PathCheck check(double jitter, PathCalls previous) =>
          checkPath(hasLink: true, router: routerOk, abroad: line(jitter), iran: ok, previous: previous);
      final weak = check(58, PathCalls.none);
      expect(weak.diagnosis.problem, PathProblem.lineWeak);
      expect(check(45, weak.calls).diagnosis.problem, PathProblem.lineWeak, reason: 'over 80% of the 50 ms limit');
      expect(check(45, PathCalls.none).diagnosis.problem, PathProblem.fine, reason: 'never weak: under the limit');
      expect(check(39, weak.calls).diagnosis.problem, PathProblem.fine, reason: 'clearly better');
    });

    test('fine, measuring, offline', () {
      final fine = verdict(vpn: ok);
      expect(fine.problem, PathProblem.fine);
      expect(fine.title, 'Router, line and VPN look fine');
      expect(fine.detail, contains('Router 3.0 ms'));
      expect(verdict().title, 'Router and line look fine');
      expect(verdict(router: HopReport.absent).title, 'The line looks fine');
      expect(verdict(abroad: HopReport.measuring).problem, PathProblem.measuring);
      expect(verdict(abroad: HopReport.measuring, vpn: down).problem, PathProblem.vpn,
          reason: 'already down: says so while checking the line');
      expect(verdict(hasLink: false).problem, PathProblem.offline);
    });
  });

  // ─────────────────────────── a steady verdict ───────────────────────────

  group('holding the verdict', () {
    final t0 = DateTime(2026, 12, 3, 12);
    HopReport line(double jitter) => HopReport(jitter > 50 ? HopHealth.weak : HopHealth.ok,
        rtt: 120, loss: 0, jitter: jitter, sent: 36, received: 36);
    PathCheck judge(PathJudge j, int second, HopReport abroad,
            {HopReport router = routerOk, HopReport iran = ok, HopReport? vpn}) =>
        j.judge(
            now: t0.add(Duration(seconds: second)),
            hasLink: true,
            router: router,
            abroad: abroad,
            iran: iran,
            vpn: vpn,
            vpnName: 'V2Box');

    test('a new weak-or-fine verdict shows once it has held for 10 seconds', () {
      final j = PathJudge();
      expect(judge(j, 0, line(58)).diagnosis.problem, PathProblem.lineWeak);
      final held = judge(j, 2, line(30));
      expect(held.diagnosis.problem, PathProblem.lineWeak, reason: 'fine for 0 s');
      expect(held.line.health, HopHealth.weak, reason: 'the tiles agree with the verdict');
      expect(held.line.jitter, 30, reason: 'with fresh numbers');
      expect(judge(j, 8, line(30)).diagnosis.problem, PathProblem.lineWeak);
      expect(judge(j, 12, line(30)).diagnosis.problem, PathProblem.fine, reason: 'fine for 10 s');

      expect(judge(j, 14, line(58)).diagnosis.problem, PathProblem.fine, reason: 'a blip');
      expect(judge(j, 16, line(30)).diagnosis.problem, PathProblem.fine);
      expect(judge(j, 18, line(58)).diagnosis.problem, PathProblem.fine, reason: 'weak again: counts from here');
      expect(judge(j, 26, line(58)).diagnosis.problem, PathProblem.fine);
      expect(judge(j, 28, line(58)).diagnosis.problem, PathProblem.lineWeak);
    });

    test('outages and measuring show at once', () {
      final j = PathJudge();
      judge(j, 0, line(30));
      expect(judge(j, 2, down, iran: down).diagnosis.problem, PathProblem.line);
      expect(judge(j, 4, HopReport.measuring).diagnosis.problem, PathProblem.measuring);
      expect(judge(j, 6, line(58)).diagnosis.problem, PathProblem.lineWeak);
      j.reset();
      expect(judge(j, 8, line(30)).diagnosis.problem, PathProblem.fine, reason: 'nothing held after a reset');
    });

    test('readings at the limits keep one verdict', () {
      // Five readings 18 s apart from a phone on Wi-Fi through IRNet's VPN.
      // Every hop's jitter hovered at its limit, and the old rules blamed the
      // VPN, the Wi-Fi and the line in turn.
      const readings = [
        // router ms, jitter; line ms, jitter; VPN ms, jitter
        (27.0, 40.0, 119.0, 42.0, 154.0, 60.0),
        (26.0, 38.0, 131.0, 47.0, 167.0, 71.0),
        (27.0, 38.0, 132.0, 52.0, 164.0, 73.0),
        (22.0, 24.0, 126.0, 48.0, 157.0, 66.0),
        (28.0, 28.0, 131.0, 58.0, 159.0, 67.0),
      ];
      HopReport hop(double rtt, double jitter, double limit, int n) =>
          HopReport(jitter >= limit ? HopHealth.weak : HopHealth.ok,
              rtt: rtt, loss: 0, jitter: jitter, sent: n, received: n);
      final j = PathJudge();
      late HopReport router, abroad, vpn;
      for (final (i, (rr, rj, lr, lj, vr, vj)) in readings.indexed) {
        router = hop(rr, rj, routerWeakJitter, 30);
        abroad = hop(lr, lj, 50.1, 36);
        vpn = hop(vr, vj, 50.1, 60);
        final check = judge(j, i * 18, abroad, router: router, vpn: vpn);
        expect(check.diagnosis.problem, PathProblem.localWeak, reason: 'reading ${i + 1}');
        expect(check.diagnosis.blame, PathHop.router);
      }
      // Alone, the last reading sits just under half and blames the line.
      expect(checkPath(hasLink: true, router: router, abroad: abroad, iran: ok, vpn: vpn).diagnosis.problem,
          PathProblem.lineWeak);
    });
  });

  // ───────────────────────────── the monitor ─────────────────────────────

  group('PathMonitor', () {
    late DateTime now;
    late PhysicalLink? link;
    late int reads;
    late List<PathProbes> built;
    late FakeProber router, udp, tcp, iran;
    late PathMonitor monitor;

    PathProbes build(PhysicalLink l) {
      router = FakeProber((_) => 3);
      udp = FakeProber((_) => 84);
      tcp = FakeProber((_) => 80);
      iran = FakeProber((_) => 12);
      final probes = PathProbes(
        router: router,
        abroadUdp: udp,
        abroadTcp: tcp,
        iran: iran,
        publicAddress: () => InternetAddress('2.179.164.204'),
      );
      built.add(probes);
      return probes;
    }

    setUp(() {
      now = DateTime(2026, 12, 3, 12);
      link = wifi(tunnel: true, service: 'V2Box');
      reads = 0;
      built = [];
      monitor = PathMonitor(
        readLink: () async {
          reads++;
          return link;
        },
        probesFor: build,
        // The default is longer on Windows, so fix it for every platform.
        refreshEvery: const Duration(seconds: 30),
        clock: () => now,
      );
    });
    tearDown(() => monitor.dispose());

    Future<void> ticks(int n) async {
      for (var i = 0; i < n; i++) {
        await monitor.runTick();
        now = now.add(const Duration(seconds: 2));
      }
    }

    int count(PathProbeKind kind) => monitor.samples.where((s) => s.kind == kind).length;

    test('router and STUN every tick, TCP every fifth, Iran every thirtieth', () async {
      await ticks(10);
      expect(count(PathProbeKind.router), 10);
      expect(count(PathProbeKind.abroadUdp), 10);
      expect(count(PathProbeKind.abroadTcp), 2);
      expect(count(PathProbeKind.iran), 1);
      expect(monitor.routerAnswered, isTrue);
      expect(monitor.publicAddress!.address, '2.179.164.204');
      expect(reads, 1, reason: 'the link is read every 30 s');
      await ticks(10);
      expect(reads, 2);
    });

    test('Iran more often while nothing abroad answers', () async {
      await ticks(1);
      udp.script = (_) => null;
      await ticks(10);
      expect(count(PathProbeKind.iran), 3, reason: 'ticks 0, 5 and 10');
    });

    test('a new link starts over; a VPN coming up only rebuilds the probes', () async {
      await ticks(3);
      final before = monitor.routeChangedAt;
      link = wifi(tunnel: false);
      monitor.onNetworkChanged();
      await ticks(1);
      expect(built, hasLength(2));
      expect(built.first.router, isA<FakeProber>().having((p) => p.closed, 'closed', isTrue));
      expect(count(PathProbeKind.router), 4, reason: 'same route: samples stay');
      expect(monitor.routeChangedAt, isNot(before));

      link = wifi(address: '192.168.10.40');
      monitor.onNetworkChanged();
      await ticks(1);
      expect(built, hasLength(3));
      expect(count(PathProbeKind.router), 1, reason: 'new route: only this tick');

      link = null;
      monitor.onNetworkChanged();
      await ticks(1);
      expect(monitor.link, isNull);
      expect(monitor.linkKnown, isTrue);
      expect(monitor.samples, isEmpty);
    });

    test('probes that can\'t run say why, and stop saying it once they can', () async {
      await ticks(1);
      tcp.unavailable = 'TCP checks can\'t go around the VPN on Linux';
      await ticks(5);
      expect(monitor.unavailable(PathProbeKind.abroadTcp), contains('Linux'));
      tcp.unavailable = null;
      await ticks(5);
      expect(monitor.unavailable(PathProbeKind.abroadTcp), isNull);
    });

    test('sleep, a suspended process and the background drop what was measured', () async {
      await ticks(3);
      monitor.onSleep();
      await ticks(2);
      expect(count(PathProbeKind.router), 3, reason: 'nothing while asleep');
      monitor.onWake();
      expect(monitor.samples, isEmpty);
      await ticks(2);
      now = now.add(const Duration(minutes: 5)); // suspended without a notice
      await ticks(1);
      expect(count(PathProbeKind.router), 1);
      monitor.paused = true;
      await ticks(2);
      expect(count(PathProbeKind.router), 1);
      monitor.paused = false;
      expect(monitor.samples, isEmpty);
    });
  });

  // ───────────────────────────── the bloc ─────────────────────────────

  group('QualityBloc path state', () {
    late DateTime now;
    late PhysicalLink? link;
    late FakeProber vpnUdp, vpnHttp, router, udp, tcp, iran;
    late InternetAddress direct;
    late QualityMonitor monitor;
    late PathMonitor path;
    late QualityBloc quality;

    setUp(() {
      now = DateTime(2026, 12, 3, 12);
      link = wifi(tunnel: true, service: 'V2Box');
      direct = InternetAddress('2.179.164.204');
      vpnUdp = FakeProber((_) => 140);
      vpnHttp = FakeProber((_) => 160);
      monitor = QualityMonitor(udp: vpnUdp, http: vpnHttp, clock: () => now);
      path = PathMonitor(
        readLink: () async => link,
        probesFor: (_) {
          router = FakeProber((_) => 3);
          udp = FakeProber((_) => 84);
          tcp = FakeProber((_) => 80);
          iran = FakeProber((_) => 12);
          return PathProbes(router: router, abroadUdp: udp, abroadTcp: tcp, iran: iran, publicAddress: () => direct);
        },
        interval: const Duration(hours: 1), // the test drives the ticks
        clock: () => now,
      );
      quality = QualityBloc(monitor: monitor, path: path, clock: () => now);
      path.start();
    });
    tearDown(() {
      path.dispose();
      monitor.stop();
    });

    Future<void> ticks(int n) async {
      for (var i = 0; i < n; i++) {
        await Future.wait([monitor.runTick(), path.runTick()]);
        now = now.add(const Duration(seconds: 2));
      }
    }

    void lookup(String ip) => quality.onIpLookup({'query': ip, 'country': 'Germany', 'countryCode': 'DE'});

    test('another app\'s VPN fails while the line works: the VPN is blamed, by name', () async {
      await pumpEventQueue();
      lookup('203.0.113.9');
      await ticks(5);
      var state = quality.buildPathState(now);
      expect(state.viaVpn, isTrue);
      expect(state.vpnName, 'V2Box');
      expect(state.tunnelName, 'utun4');
      expect(state.check!.diagnosis.problem, PathProblem.fine);

      vpnUdp.script = (_) => null;
      vpnHttp.script = (_) => null;
      await ticks(6);
      state = quality.buildPathState(now);
      expect(state.check!.vpn!.health, HopHealth.down);
      expect(state.check!.diagnosis.problem, PathProblem.vpn);
      expect(state.check!.diagnosis.detail, contains('V2Box'));
    });

    test('the line fails under the VPN: the line is blamed, not the VPN', () async {
      await pumpEventQueue();
      lookup('203.0.113.9');
      await ticks(3);
      for (final p in [udp, tcp, iran, vpnUdp, vpnHttp]) {
        p.script = (_) => null;
      }
      await ticks(12);
      final d = quality.buildPathState(now).check!.diagnosis;
      expect(d.problem, PathProblem.line);
      expect(d.blame, PathHop.line);
    });

    test('probes that come out at the VPN\'s exit didn\'t get around it', () async {
      await pumpEventQueue(); // the link, VPN in front, is seen now
      direct = InternetAddress('203.0.113.9');
      await ticks(1);
      lookup('203.0.113.9'); // the exit, looked up after that
      await ticks(5);
      final check = quality.buildPathState(now).check!;
      expect(check.line.health, HopHealth.unavailable);
      expect(check.line.note, contains('V2Box'));
      expect(check.diagnosis.problem, PathProblem.cantBypass);
    });

    test('an exit looked up before the VPN came up proves nothing', () async {
      await pumpEventQueue();
      link = wifi(); // no VPN yet
      path.onNetworkChanged();
      await ticks(1);
      lookup('2.179.164.204'); // the line's own address
      now = now.add(const Duration(seconds: 1));
      link = wifi(tunnel: true, service: 'V2Box'); // the VPN comes up
      path.onNetworkChanged();
      await ticks(5);
      final state = quality.buildPathState(now);
      expect(state.viaVpn, isTrue);
      expect(state.check!.line.health, HopHealth.ok);
    });

    test('no link found: offline only when nothing gets through', () async {
      await pumpEventQueue();
      link = null;
      path.onNetworkChanged();
      lookup('2.179.164.204');
      await ticks(5);
      var state = quality.buildPathState(now);
      expect(state.check!.diagnosis.problem, PathProblem.fine, reason: 'traffic flows: the link just wasn\'t found');
      expect(state.check!.diagnosis.title, 'The line looks fine');
      vpnUdp.script = (_) => null;
      vpnHttp.script = (_) => null;
      await ticks(6);
      state = quality.buildPathState(now);
      expect(state.check!.diagnosis.problem, PathProblem.offline);
    });

    test('the verdict shown is stored minute by minute while the check runs, and nothing when it doesn\'t',
        () async {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({'flutter.qualityMonitoring': false});
      sqfliteFfiInit();
      final db = await AppDatabase.openAt(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
      addTearDown(db.close);
      final store = QualityStore(db);
      now = DateTime.now().subtract(const Duration(minutes: 30));
      final start = now;
      final recorded = QualityBloc(monitor: monitor, path: path, clock: () => now, database: () async => db);
      await recorded.initialize();
      Future<List<PathMinute>> stored() async {
        await recorded.flush();
        return store.pathMinutes(from: 0, to: epochSecondsOf(now) + 60);
      }

      // Network quality runs, but nobody has looked at the card: not checked.
      monitor.interval = const Duration(hours: 1); // its timer never fires: the test drives the ticks
      monitor.start();
      monitor.interval = const Duration(seconds: 2);
      lookup('203.0.113.9');
      await ticks(5);
      expect(await stored(), isEmpty);

      // The card is on screen: what it shows is timed.
      final sub = recorded.pathState.listen((_) {});
      await pumpEventQueue();
      await ticks(15);
      var minutes = await stored();
      expect(minutes.map((m) => m.problem).toSet(), {PathProblem.fine});
      final fine = minutes.fold(0.0, (t, m) => t + m.seconds);
      expect(fine, inInclusiveRange(20, 30), reason: 'about 15 ticks of 2 s, less the measuring ones');
      expect(minutes.first.reason, 'router, line and VPN looked fine');

      // The VPN fails: the outage shows at once and is stored with its hop.
      vpnUdp.script = (_) => null;
      vpnHttp.script = (_) => null;
      await ticks(8);
      // Off screen, the check keeps running for its grace minute, and so
      // does the history.
      await sub.cancel();
      await ticks(8);
      expect(path.isRunning, isTrue);
      minutes = await stored();
      final vpn = minutes.where((m) => m.problem == PathProblem.vpn).toList();
      expect(vpn, isNotEmpty);
      expect(vpn.every((m) => m.blame == PathHop.vpn), isTrue);
      expect(vpn.last.reason, startsWith('nothing got through the VPN while the line worked'));
      final down = vpn.fold(0.0, (t, m) => t + m.seconds);
      expect(down, greaterThanOrEqualTo(12), reason: 'grace minute included');

      // Network quality stops, and the check with it: nothing more is stored.
      monitor.stop();
      await pumpEventQueue();
      expect(path.isRunning, isFalse);
      final total = (await stored()).fold(0.0, (t, m) => t + m.seconds);
      await ticks(5);
      expect((await stored()).fold(0.0, (t, m) => t + m.seconds), total);
      expect(total, lessThanOrEqualTo(now.difference(start).inSeconds));

      // The dashboard and the report carry it.
      await recorded.reload();
      final dashboard = await recorded.dashboard.first;
      // The VPN looks weak (losing packets) before it's called down.
      expect(dashboard.pathBins.values.expand((b) => b.verdicts).map((v) => v.problem).toSet(),
          containsAll([PathProblem.fine, PathProblem.vpn]));
      expect(dashboard.pathBins.values.expand((b) => b.verdicts).every((v) => v.problem != PathProblem.measuring),
          isTrue, reason: 'measuring is not a verdict');
      expect(dashboard.pathCheckable, isTrue, reason: 'a minute without a verdict is one the card was closed');
      final report = (await recorded.report())!;
      expect(report.pathMinutes, isNotEmpty);
      expect(report.pathBins.keys, dashboard.pathBins.keys);
      await recorded.dispose();
    });

    test('runs only while watched and Network quality is on', () async {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({'flutter.qualityMonitoring': false});
      path.stop();
      final watched = QualityBloc(
          monitor: monitor, path: path, clock: () => now, database: () async => throw StateError('no database'));
      await watched.initialize();
      final sub = watched.pathState.listen((_) {});
      expect(path.isRunning, isFalse, reason: 'Network quality is off');
      monitor.start();
      await pumpEventQueue();
      expect(path.isRunning, isTrue);
      await sub.cancel();
      expect(path.isRunning, isTrue, reason: 'a minute\'s grace after the card goes');
      monitor.stop();
      await pumpEventQueue();
      expect(path.isRunning, isFalse, reason: 'stops with Network quality');
      await watched.dispose();
    });
  });
}

int epochSecondsOf(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
