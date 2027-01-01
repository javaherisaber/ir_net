import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/utils/notifier.dart';
import 'package:ir_net/v2ray/app_list.dart';
import 'package:ir_net/v2ray/share_link.dart';
import 'package:ir_net/v2ray/subscription.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray/xray_config.dart';
import 'package:ir_net/v2ray/xray_runner.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

const _uuid = 'b831381d-6324-4d53-ad4f-8cda48b30811';

V2rayProfile _trojan(String host) => ShareLinkParser.parse('trojan://pw@$host:443?security=tls#$host');

// ───────────────────── tiny protobuf writer for .dat fixtures ─────────────────────

List<int> _varint(int v) {
  final out = <int>[];
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return out;
}

List<int> _field(int number, List<int> payload) => [..._varint(number << 3 | 2), ..._varint(payload.length), ...payload];

Uint8List _geoip(Map<String, List<int>> codes) => Uint8List.fromList([
      for (final e in codes.entries)
        ..._field(1, [
          ..._field(1, utf8.encode(e.key)),
          ..._field(2, [..._field(1, e.value), 0x10, 8]),
        ]),
    ]);

Uint8List _geosite(Map<String, String> codes) => Uint8List.fromList([
      for (final e in codes.entries)
        ..._field(1, [
          ..._field(1, utf8.encode(e.key)),
          ..._field(2, [0x08, 2, ..._field(2, utf8.encode(e.value))]),
        ]),
    ]);

List<Map<String, dynamic>> _rulesOf(Map<String, dynamic> config) =>
    ((config['routing'] as Map)['rules'] as List).cast<Map<String, dynamic>>();

void main() {
  group('Auto, fragment and app rules in the Xray config', () {
    test('Auto puts several configs behind a least-ping balancer with health probes', () {
      final a = _trojan('a.example.com'), b = _trojan('b.example.com');
      final c = XrayConfigBuilder.connection(a, socksPort: 1080, httpPort: 1081, balanced: [a, b]);

      final outbounds = (c['outbounds'] as List).cast<Map>();
      expect(outbounds.map((o) => o['tag']), ['proxy-0', 'proxy-1', 'direct', 'block']);
      final balancer = ((c['routing'] as Map)['balancers'] as List).single as Map;
      expect(balancer['selector'], ['proxy-']);
      expect(balancer['strategy'], {'type': 'leastPing'});
      expect(balancer['fallbackTag'], 'proxy-0');
      expect((c['observatory'] as Map)['subjectSelector'], ['proxy-']);
      expect((c['observatory'] as Map)['probeURL'], XrayConfigBuilder.probeUrl);

      final rules = _rulesOf(c);
      expect(rules.first, {'inboundTag': ['dns-internal'], 'balancerTag': 'auto'},
          reason: 'Xray\'s own DNS goes through the balancer too');
      expect(rules.last, {'network': 'tcp,udp', 'balancerTag': 'auto'});
      expect((c['dns'] as Map)['tag'], 'dns-internal');
      expect(c['log'], isNot(contains('access')), reason: 'the access log names the config in use');
    });

    test('a single config keeps the plain "proxy" outbound and no access log', () {
      final a = _trojan('a.example.com');
      final c = XrayConfigBuilder.connection(a, socksPort: 1080, httpPort: 1081, balanced: [a]);
      expect((c['outbounds'] as List).map((o) => o['tag']), ['proxy', 'direct', 'block']);
      expect(c, isNot(contains('observatory')));
      expect(c['routing'] as Map, isNot(contains('balancers')));
      expect(c['log'], {'loglevel': 'warning', 'access': 'none'});
    });

    test('Auto in Tunnel mode keeps DNS capture first and pins every server', () {
      final a = _trojan('a.example.com'), b = _trojan('b.example.com');
      final c = XrayConfigBuilder.tunnel(a,
          httpPort: 1081,
          os: 'macos',
          balanced: [a, b],
          hosts: {
            'a.example.com': ['203.0.113.1'],
            'b.example.com': ['203.0.113.2'],
          });
      final rules = _rulesOf(c);
      expect(rules.first['outboundTag'], 'dns-out');
      expect(rules[1], {'inboundTag': ['dns-internal'], 'balancerTag': 'auto'});
      for (final o in (c['outbounds'] as List).cast<Map>().where((o) => '${o['tag']}'.startsWith('proxy-'))) {
        expect((o['streamSettings'] as Map)['sockopt'], XrayConfigBuilder.pinnedSockopt);
      }
      expect(c['log'], {'loglevel': 'warning'}, reason: 'the privileged helpers refuse any "access" key');
    });

    test('fragment splits the TLS handshake of TLS and REALITY configs only', () {
      const f = FragmentOptions(length: '50-80', delay: '5-9');
      final tls = _trojan('a.example.com');
      final reality = ShareLinkParser.parse(
          'vless://$_uuid@r.example.com:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk=SbVKOEMjK0sIlbwg4akyBg5mL5KZwwB-ed4eEE7YnRc&sid=6ba85179e30d4fc2#R');
      final plain = ShareLinkParser.parse('vless://$_uuid@p.example.com:80?type=ws&path=%2F#P');
      expect(XrayConfigBuilder.fragmentApplies(tls), isTrue);
      expect(XrayConfigBuilder.fragmentApplies(reality), isTrue);
      expect(XrayConfigBuilder.fragmentApplies(plain), isFalse);

      final c = XrayConfigBuilder.connection(tls, socksPort: 1080, httpPort: 1081, fragment: f);
      final stream = ((c['outbounds'] as List).first as Map)['streamSettings'] as Map;
      expect(stream['finalmask'], {
        'tcp': [
          {
            'type': 'fragment',
            'settings': {'packets': 'tlshello', 'length': '50-80', 'delay': '5-9'},
          }
        ],
      });
      final off = XrayConfigBuilder.connection(tls, socksPort: 1080, httpPort: 1081);
      expect(((off['outbounds'] as List).first as Map)['streamSettings'] as Map, isNot(contains('finalmask')));
    });

    test('apps that skip the VPN become a process rule ahead of everything else', () {
      final c = XrayConfigBuilder.connection(_trojan('a.example.com'),
          socksPort: 1080, httpPort: 1081, bypassApps: ['Telegram', '/Applications/Bank.app/']);
      expect(_rulesOf(c).first, {
        'process': ['Telegram', '/Applications/Bank.app/'],
        'outboundTag': 'direct',
      });
      final none = XrayConfigBuilder.connection(_trojan('a.example.com'), socksPort: 1080, httpPort: 1081);
      expect(_rulesOf(none).where((r) => r.containsKey('process')), isEmpty);
    });

    test('settings round-trip through JSON', () {
      const s = V2raySettings(
        fragment: true,
        fragmentOptions: FragmentOptions(length: '10-20', delay: '1-2'),
        iranDirect: true,
        iranExtra: true,
        bypassApps: ['org.telegram.messenger'],
        connectOnLaunch: true,
        autoReconnect: false,
        notify: false,
      );
      final back = V2raySettings.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(back.fragment, isTrue);
      expect(back.fragmentOptions.length, '10-20');
      expect(back.fragmentOptions.delay, '1-2');
      expect(back.iranDirect, isTrue);
      expect(back.iranExtra, isTrue);
      expect(back.bypassApps, ['org.telegram.messenger']);
      expect(back.connectOnLaunch, isTrue);
      expect(back.autoReconnect, isFalse);
      expect(back.notify, isFalse);
      // Older saved settings: reconnect and notifications default on.
      final old = V2raySettings.fromJson(const {});
      expect(old.autoReconnect, isTrue);
      expect(old.notify, isTrue);
      expect(old.fragment, isFalse);
      expect(old.iranExtra, isFalse);
    });
  });

  group('the config in use', () {
    test('is read from Xray access log lines', () {
      expect(outboundTagIn('2026/11/24 from 127.0.0.1:5000 accepted tcp:x.com:443 [socks -> proxy-3]'), 'proxy-3');
      expect(outboundTagIn('from 10.0.0.2:5 accepted udp:1.1.1.1:53 [tun >> proxy-0] email: a'), 'proxy-0');
      expect(outboundTagIn('from 1.2.3.4:5 accepted tcp:y.ir:443 [http -> direct]'), isNull);
      expect(outboundTagIn('Xray 26.11.9 started'), isNull);
    });
  });

  group('sharing', () {
    test('a WireGuard config exports to a .conf that imports back the same', () {
      const conf = '''
[Interface]
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
Address = 172.16.0.2/32, 2606:4700:110:8a36::1/128
MTU = 1280
# Reserved = 1,2,3

[Peer]
PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = engage.example.com:2408
PersistentKeepalive = 25
''';
      final first = ShareLinkParser.parseText(conf, nameHint: 'warp').profiles.single;
      expect(first.wireguard!.reserved, [1, 2, 3]);
      final exported = ShareLinkParser.wireGuardConf(first);
      expect(exported, contains('# Reserved = 1,2,3'));
      expect(exported, contains('Endpoint = engage.example.com:2408'));

      final again = ShareLinkParser.parseText(exported, nameHint: 'warp').profiles.single;
      expect(again.credential, first.credential);
      expect(again.address, first.address);
      expect(again.port, first.port);
      expect(again.wireguard!.publicKey, first.wireguard!.publicKey);
      expect(again.wireguard!.addresses, first.wireguard!.addresses);
      expect(again.wireguard!.reserved, [1, 2, 3]);
      expect(again.wireguard!.mtu, 1280);
      expect(again.wireguard!.keepAlive, 25);
      expect(ShareLinkParser.wireGuardConf(again), exported);

      // The share link (what the QR code holds) imports back too.
      expect(ShareLinkParser.parse(first.link).wireguard!.reserved, [1, 2, 3]);
    });

    test('chosen apps read as names', () {
      expect(AppLister.labelFor('/Applications/Mellat Bank.app/'), 'Mellat Bank');
      expect(AppLister.labelFor('org.telegram.messenger', const [AppChoice('Telegram', 'org.telegram.messenger')]),
          'Telegram');
      expect(AppLister.labelFor('Telegram'), 'Telegram');
    });
  });

  group('V2rayBloc', () {
    late Directory tmp;
    late FakeEngine engine;
    late V2rayBloc bloc;
    late List<({String title, String body})> notes;
    late List<String> shade;
    late http.Client Function() httpClient;
    final baseDelay = V2rayBloc.reconnectBaseDelay;
    final maxDelay = V2rayBloc.reconnectMaxDelay;
    final launchDelay = V2rayBloc.launchConnectDelay;
    var expire = 0;

    V2rayBloc newBloc(FakeEngine e) => V2rayBloc(
          engine: e,
          waitForNetwork: () async {},
          httpClient: () => httpClient(),
          subscriptionClient: SubscriptionClient(
            httpClient: () => MockClient((req) async => http.Response(
                  base64.encode(utf8.encode('trojan://pw@s1.example.com:443?security=tls#S1\n'
                      'trojan://pw@s2.example.com:443?security=tls#S2\n'
                      'trojan://pw@s3.example.com:443?security=tls#S3')),
                  200,
                  headers: {
                    'subscription-userinfo': 'upload=1; download=2; total=100; expire=$expire',
                    'profile-title': 'Work',
                  },
                )),
          ),
        );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('irnet_v2ray_extras');
      engine = FakeEngine(tmp);
      notes = [];
      expire = 0;
      httpClient = () => MockClient((_) async => http.Response('nope', 404));
      AppNotifier.override = (title, body, id) async => notes.add((title: title, body: body));
      bloc = newBloc(engine);
      await bloc.initialize();
    });

    tearDown(() async {
      AppNotifier.override = null;
      AppNotifier.cancelOverride = null;
      V2rayBloc.reconnectBaseDelay = baseDelay;
      V2rayBloc.reconnectMaxDelay = maxDelay;
      V2rayBloc.launchConnectDelay = launchDelay;
      await bloc.dispose();
      await tmp.delete(recursive: true);
    });

    /// Reconnect waits of 10, 20, then 40 ms.
    void fastRetries() {
      V2rayBloc.reconnectBaseDelay = const Duration(milliseconds: 10);
      V2rayBloc.reconnectMaxDelay = const Duration(milliseconds: 40);
    }

    /// As on Android: [shade] holds the titles of the alerts still showing.
    void androidShade() {
      final showing = <String, String>{};
      shade = [];
      AppNotifier.override = (title, body, id) async {
        showing[id ?? title] = title;
        shade = showing.values.toList();
      };
      AppNotifier.cancelOverride = (id) async {
        showing.remove(id);
        shade = showing.values.toList();
      };
    }

    Future<String> addSubscription() async {
      await bloc.importText('https://sub.example.com/x');
      return bloc.value.subscriptions.single.id;
    }

    test('Auto connects to a group\'s working configs, fastest first, and names the one in use', () async {
      final group = await addSubscription();
      final ids = bloc.value.profilesOf(group).map((p) => p.id).toList();
      expect(bloc.autoCandidates(group).map((p) => p.id), ids);

      await bloc.select(AutoSelect.idFor(group));
      await bloc.connect();
      final c = bloc.value.connection;
      expect(c.isConnected, isTrue);
      expect(c.profileId, AutoSelect.idFor(group));
      expect(c.profileName, 'Auto · Work');
      expect(engine.connects.single.ids, ids);

      engine.activeOutboundTag = 'proxy-2';
      bloc.refreshActive();
      expect(bloc.value.connection.activeProfileId, ids[2]);

      // Removing the subscription drops the Auto selection with it.
      await bloc.disconnect();
      await bloc.removeSubscription(group);
      expect(bloc.value.selectedId, isNull);
    });

    test('fragment, apps and Iran direct reach the engine and reconnect a live VPN', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      expect(engine.connects.last.options.fragment, isNull);

      await bloc.setFragment(true);
      expect(engine.connects, hasLength(2));
      expect(engine.connects.last.options.fragment!.packets, 'tlshello');

      await bloc.setFragmentOptions(const FragmentOptions(length: '20-40', delay: '3-6'));
      expect(engine.connects, hasLength(3));
      expect(engine.connects.last.options.fragment!.length, '20-40');

      await bloc.setBypassApps(['org.telegram.messenger']);
      expect(engine.connects, hasLength(4));
      expect(engine.connects.last.options.bypassApps, ['org.telegram.messenger']);

      // Settings that don't change the connection don't reconnect.
      await bloc.setConnectOnLaunch(true);
      await bloc.setNotify(false);
      expect(engine.connects, hasLength(4));
    });

    test('reconnect waits double each time, up to a minute, and never run out', () {
      expect(V2rayBloc.reconnectDelay(0), const Duration(seconds: 2));
      expect(V2rayBloc.reconnectDelay(1), const Duration(seconds: 4));
      expect(V2rayBloc.reconnectDelay(4), const Duration(seconds: 32));
      expect(V2rayBloc.reconnectDelay(5), const Duration(minutes: 1));
      expect(V2rayBloc.reconnectDelay(1000), const Duration(minutes: 1));
    });

    test('a VPN that stops answering stays up while IRNet checks it again, with backoff', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();

      await bloc.checkHealth();
      expect(engine.probes, 1);

      engine.probeResult = () => false;
      await bloc.checkHealth();
      expect(bloc.value.connection.reconnecting, isFalse, reason: 'one failure can be a blip');
      await bloc.checkHealth();
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(bloc.value.connection.isConnected, isTrue, reason: 'the tunnel stays up, so nothing goes around it');
      expect(bloc.value.connection.isOn, isTrue);
      expect(notes.single.title, 'VPN not responding');

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(engine.connects, hasLength(1), reason: 'the server doesn\'t answer either: a new connection wouldn\'t');
      expect(engine.disconnects, 0);
      // 10, 20, 40, 40… ms apart: a handful of checks, not one every tick.
      expect(engine.probes - 3, inInclusiveRange(4, 9));
      await bloc.checkHealth();
      expect(engine.probes - 3, inInclusiveRange(4, 9), reason: 'the minute check stays out of it');

      engine.probeResult = () => true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(bloc.value.connection.isConnected, isTrue);
      expect(notes.map((n) => n.title), ['VPN not responding', 'VPN reconnected']);
      final probes = engine.probes;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.probes, probes, reason: 'back to the minute check');
    });

    test('a VPN that stops answering while its server does connects again beside the old one', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.probeResult = () => engine.connects.length > 1;
      engine.helps = true;
      await bloc.checkHealth();
      await bloc.checkHealth();
      expect(engine.helpsAsked, 0, reason: 'not before it counts as not answering');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.connects, hasLength(2));
      expect(engine.disconnects, 0, reason: 'nothing goes around the VPN meanwhile');
      expect(bloc.value.connection.isConnected, isTrue);
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(notes.map((n) => n.title), ['VPN not responding', 'VPN reconnected']);
    });

    test('connecting again that doesn\'t help backs off like the checks', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.probeResult = () => false;
      engine.helps = true;
      await bloc.checkHealth();
      await bloc.checkHealth();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(engine.connects.length, inInclusiveRange(3, 9));
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(engine.disconnects, 0);
      await bloc.disconnect();
      final connects = engine.connects.length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.connects, hasLength(connects), reason: 'the user ended it');
    });

    test('after a network change one failed check is enough', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.probeResult = () => false;
      bloc.onNetworkChanged();
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(engine.connects, hasLength(1));
    });

    test('a dropped VPN starts again at once and says so', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();

      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bloc.value.connection.isConnected, isTrue);
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(engine.connects, hasLength(2));
      expect(notes.map((n) => n.title), ['VPN disconnected', 'VPN reconnected']);
      expect(notes.first.body, 'Reconnecting to T…');
    });

    test('Android: the alert about a drop goes away once the VPN answers again', () async {
      fastRetries();
      androidShade();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();

      engine.probeResult = () => false;
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(engine.connects, hasLength(2));
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(shade, ['VPN disconnected'], reason: 'it runs again but doesn\'t answer yet');

      engine.probeResult = () => true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(shade, isEmpty);
    });

    test('Android: connecting again by hand takes the alert away too', () async {
      androidShade();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();

      // Turned off by another VPN app: IRNet doesn't reconnect by itself.
      engine.events$.add(const EngineStopped.revoked());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bloc.value.connection.isOn, isFalse);
      expect(shade, ['VPN disconnected']);

      await bloc.setNotify(false);
      await bloc.connect();
      await Future<void>.delayed(Duration.zero);
      expect(bloc.value.connection.isConnected, isTrue);
      expect(shade, isEmpty);
    });

    test('a core that stops while a reconnect check waits is started again once the check ends', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.probeResult = () => false;
      await bloc.checkHealth();
      await bloc.checkHealth();
      expect(bloc.value.connection.reconnecting, isTrue);
      expect(bloc.value.connection.isConnected, isTrue);

      // The next check hangs: Android killed the VPN's process, which
      // answers nothing until the check times out.
      final check = Completer<bool>();
      engine.probeResult = () => check.future;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final probes = engine.probes;
      engine.events$.add(const EngineStopped('The VPN\'s process was killed'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(engine.connects, hasLength(1), reason: 'the check still waits');
      expect(bloc.value.connection.error, 'The VPN\'s process was killed');

      engine.probeResult = () => true;
      check.complete(false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(engine.connects, hasLength(2), reason: 'started again, not left waiting for a check that never comes');
      expect(engine.probes, greaterThan(probes));
      final c = bloc.value.connection;
      expect(c.isConnected, isTrue);
      expect(c.reconnecting, isFalse);
      expect(notes.map((n) => n.title), ['VPN not responding', 'VPN reconnected']);
    });

    test('a VPN that won\'t start again is retried with backoff until it does', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();

      engine.failWith = const VpnException('network unreachable');
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(engine.attempts, 2, reason: 'the first restart is immediate');
      var c = bloc.value.connection;
      expect(c.reconnecting, isTrue);
      expect(c.isOn, isTrue);
      expect(c.phase, ConnectionPhase.failed);
      expect(c.error, 'network unreachable');

      await Future<void>.delayed(const Duration(milliseconds: 250));
      // 0, 10, 30, 70, 110, 150, 190, 230 ms: backing off, then every 40 ms.
      expect(engine.attempts - 1, inInclusiveRange(5, 9));
      final attempts = engine.attempts;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(engine.attempts, greaterThan(attempts + 2), reason: 'it never gives up');
      expect(notes.map((n) => n.title), ['VPN disconnected'], reason: 'one notice, not one per attempt');

      engine.failWith = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      c = bloc.value.connection;
      expect(c.isConnected, isTrue);
      expect(c.reconnecting, isFalse);
      expect(notes.map((n) => n.title), ['VPN disconnected', 'VPN reconnected']);
    });

    test('a core that keeps stopping right after it starts is started again with backoff', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      final sub = bloc.state.listen((s) {
        if (s.connection.isConnected && s.connection.reconnecting) {
          scheduleMicrotask(() => engine.events$.add(const EngineStopped('core crashed')));
        }
      });
      engine.probeResult = () => false;
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await sub.cancel();
      expect(engine.connects.length - 1, inInclusiveRange(5, 9), reason: 'not restarted in a tight loop');
      expect(bloc.value.connection.reconnecting, isTrue);
    });

    test('Disconnect, Connect or another config end the reconnect', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      final u = bloc.value.profiles.firstWhere((p) => p.name == 'U').id;
      await bloc.connect();

      // Disconnect while the core is down.
      engine.failWith = const VpnException('network unreachable');
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await bloc.toggle();
      expect(bloc.value.connection.phase, ConnectionPhase.disconnected);
      expect(bloc.value.connection.reconnecting, isFalse);
      final attempts = engine.attempts;
      engine.failWith = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.attempts, attempts, reason: 'no more attempts');

      // Another config while the VPN only stays silent.
      await bloc.connect();
      engine.probeResult = () => false;
      await bloc.checkHealth();
      await bloc.checkHealth();
      expect(bloc.value.connection.reconnecting, isTrue);
      await bloc.select(u);
      expect(bloc.value.connection.profileId, u);
      expect(bloc.value.connection.reconnecting, isFalse);
      final probes = engine.probes;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.probes, probes);
      expect(engine.connects, hasLength(3), reason: 'only the user\'s connects');
    });

    test('a VPN turned off outside IRNet stays off', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.events$.add(const EngineStopped.revoked());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bloc.value.connection.phase, ConnectionPhase.disconnected);
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(engine.connects, hasLength(1));
      expect(notes.single.body, contains('turned off outside IRNet'));
    });

    test('a VPN that stopped for good (a shared VPN\'s hotspot is gone) stays off, and says why', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      const why = 'Can\'t reach the sharing device\'s hotspot “AndroidShare_5521”. If sharing is still on there, scan '
          'its code again.';
      engine.events$.add(const EngineStopped.lasting(why));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final c = bloc.value.connection;
      expect(c.phase, ConnectionPhase.failed);
      expect(c.reconnecting, isFalse);
      expect(c.error, why);
      expect(engine.connects, hasLength(1), reason: 'reconnecting would only bring up Android\'s search for it');
      expect(notes.single.body, 'T stopped: $why');
    });

    test('a restart that can\'t work (the shared VPN\'s hotspot is gone by now) ends the reconnect', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      // Android killed the VPN; its restart doesn't find the hotspot.
      const why = 'Can\'t reach the sharing device\'s hotspot “AndroidShare_5521”. If sharing is still on there, scan '
          'its code again.';
      engine.failWith = const VpnException(why, lasting: true);
      engine.events$.add(const EngineStopped('The VPN\'s process was killed'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final c = bloc.value.connection;
      expect(engine.attempts, 2, reason: 'the restart, and no more');
      expect(c.phase, ConnectionPhase.failed);
      expect(c.reconnecting, isFalse);
      expect(c.error, why);
      expect(notes.map((n) => n.title), ['VPN disconnected', 'VPN not reconnected']);
    });

    test('Disconnect ends a connect that still waits for its hotspot, and another Connect replaces it', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      final u = bloc.value.profiles.firstWhere((p) => p.name == 'U').id;
      engine.hold = Completer<void>();
      final first = bloc.connect();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(bloc.value.connection.phase, ConnectionPhase.connecting);
      await bloc.toggle().timeout(const Duration(seconds: 1));
      await first;
      expect(bloc.value.connection.phase, ConnectionPhase.disconnected);
      expect(bloc.value.connection.error, isNull);
      expect(engine.connects, isEmpty);

      engine.hold = Completer<void>();
      unawaited(bloc.connect());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await bloc.connect(u).timeout(const Duration(seconds: 1));
      expect(bloc.value.connection.isConnected, isTrue);
      expect(bloc.value.connection.profileId, u);
      expect(engine.connects.single.profiles.single.id, u);
    });

    test('Disconnect while switching to a shared VPN that still joins its hotspot is no drop', () async {
      await bloc.setAutoReconnect(true);
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      final t = bloc.value.profiles.firstWhere((p) => p.name == 'T').id;
      final u = bloc.value.profiles.firstWhere((p) => p.name == 'U').id;
      await bloc.connect(t);
      expect(bloc.value.connection.isConnected, isTrue);
      notes.clear();
      final reconnecting = <bool>[];
      final watch = bloc.state.listen((v) => reconnecting.add(v.connection.reconnecting));

      // The engine stops T to join U's hotspot (a share over a hotspot isn't
      // changed in place), and Disconnect comes while it joins.
      engine.hold = Completer<void>();
      final change = bloc.connect(u);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await bloc.toggle().timeout(const Duration(seconds: 1));
      await change;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await watch.cancel();
      expect(bloc.value.connection.phase, ConnectionPhase.disconnected);
      expect(bloc.value.connection.error, isNull);
      expect(reconnecting, everyElement(isFalse), reason: 'the user stopped it: nothing to bring back');
      expect(notes, isEmpty);
      expect(engine.attempts, 2, reason: 'T, then U, and no reconnect');
      expect(engine.disconnects, 1, reason: 'Disconnect still stops what the engine started for U');
    });

    test('another Connect while switching to a shared VPN that joins its hotspot replaces it quietly', () async {
      await bloc.setAutoReconnect(true);
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      final t = bloc.value.profiles.firstWhere((p) => p.name == 'T').id;
      final u = bloc.value.profiles.firstWhere((p) => p.name == 'U').id;
      await bloc.connect(t);
      notes.clear();
      engine.hold = Completer<void>();
      unawaited(bloc.connect(u));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await bloc.connect(t).timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bloc.value.connection.isConnected, isTrue);
      expect(bloc.value.connection.profileId, t);
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(notes, isEmpty);
      expect(engine.attempts, 3);
    });

    test('turning auto-reconnect off stops a reconnect in progress', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.failWith = const VpnException('network unreachable');
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await bloc.setAutoReconnect(false);
      final c = bloc.value.connection;
      expect(c.reconnecting, isFalse);
      expect(c.phase, ConnectionPhase.failed);
      expect(c.error, 'network unreachable');
      final attempts = engine.attempts;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.attempts, attempts);
    });

    test('a reconnect with no config left to connect to ends and says so', () async {
      fastRetries();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.connect();
      engine.failWith = const VpnException('network unreachable');
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await bloc.removeProfile(bloc.value.profiles.single.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bloc.value.connection.reconnecting, isFalse);
      expect(bloc.value.connection.isOn, isFalse);
      expect(notes.last.title, 'VPN not reconnected');
    });

    test('without auto-reconnect a drop is only reported; without notifications nothing is shown', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.setAutoReconnect(false);
      await bloc.connect();
      engine.events$.add(const EngineStopped('core crashed'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bloc.value.connection.phase, ConnectionPhase.failed);
      expect(engine.connects, hasLength(1));
      expect(notes.single.body, contains('core crashed'));

      await bloc.setNotify(false);
      await bloc.connect();
      engine.events$.add(const EngineStopped('again'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(notes, hasLength(1));
    });

    test('subscriptions about to expire or low on data warn once a day', () async {
      expire = DateTime.now().add(const Duration(hours: 30)).millisecondsSinceEpoch ~/ 1000;
      await addSubscription();
      await bloc.checkSubscriptionAlerts();
      expect(notes.map((n) => n.title), unorderedEquals(['Subscription expiring', 'Subscription data low']));
      expect(notes.firstWhere((n) => n.title == 'Subscription expiring').body, 'Work expires in 2 days.');

      await bloc.checkSubscriptionAlerts();
      expect(notes, hasLength(2), reason: 'already warned today');
    });

    test('the Quick Settings tile forgets a connection whose config was removed', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      final ids = bloc.value.profiles.map((p) => p.id).toList();
      final store = V2rayStore();
      Future<String?> saved() async => (await SharedPreferences.getInstance()).getString('v2ray.quickConnect');

      await store.saveQuickConnect({'profileId': ids[0], 'config': '{}'});
      await bloc.removeProfile(ids[1]);
      expect(await saved(), isNotNull, reason: 'another config was removed');
      await bloc.removeProfile(ids[0]);
      expect(await saved(), isNull);
    });

    test('removes the VPN plugin\'s geo copies but keeps imported ones', () async {
      final dir = await Directory('${tmp.path}/geo').create();
      for (final name in ['geoip.dat', 'geosite.dat', 'geoip-only-cn-private.dat', 'iran-geoip.dat']) {
        await File('${dir.path}/$name').writeAsString('x');
      }
      final removed = await V2rayBloc.removeUntrackedGeoFiles(dir, ['geosite.dat', 'iran-geoip.dat']);
      expect(removed, ['geoip.dat', 'geoip-only-cn-private.dat']);
      final left = dir.listSync().map((f) => f.uri.pathSegments.last).toList()..sort();
      expect(left, ['geosite.dat', 'iran-geoip.dat'], reason: 'imported files stay');
    });

    group('stop on sleep', () {
      setUp(() async {
        await bloc.importText('trojan://pw@t.example.com:443?security=tls#T\ntrojan://pw@u.example.com:443?security=tls#U');
      });

      test('disconnects for sleep and reconnects the same config on wake, quietly', () async {
        final u = bloc.value.profiles.firstWhere((p) => p.name == 'U').id;
        await bloc.connect(u);
        await bloc.stopForSleep();
        expect(bloc.value.connection.phase, ConnectionPhase.disconnected);
        expect(engine.disconnects, 1);

        await bloc.resumeAfterSleep();
        expect(bloc.value.connection.isConnected, isTrue);
        expect(engine.connects.last.id, u);
        expect(notes, isEmpty, reason: 'a planned stop is not a drop');

        await bloc.resumeAfterSleep();
        expect(engine.connects, hasLength(2), reason: 'only once per sleep');
      });

      test('leaves the VPN off when it was off at sleep, or when the user acted meanwhile', () async {
        await bloc.stopForSleep();
        await bloc.resumeAfterSleep();
        expect(engine.connects, isEmpty);

        await bloc.connect();
        await bloc.stopForSleep();
        await bloc.connect(); // the user reconnected first
        await bloc.resumeAfterSleep();
        expect(engine.connects, hasLength(2));
      });

      test('retries a reconnect that fails while the network comes back, quietly', () async {
        fastRetries();
        await bloc.connect();
        await bloc.stopForSleep();
        engine.failWith = const VpnException('network unreachable');
        await bloc.resumeAfterSleep();
        expect(bloc.value.connection.reconnecting, isTrue);
        engine.failWith = null;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(bloc.value.connection.isConnected, isTrue);
        expect(bloc.value.connection.reconnecting, isFalse);
        expect(notes, isEmpty);
      });

      test('keeps trying after sleep, and says so once when it takes a while', () async {
        fastRetries();
        await bloc.connect();
        await bloc.stopForSleep();
        engine.failWith = const VpnException('network unreachable');
        await bloc.resumeAfterSleep();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(bloc.value.connection.phase, ConnectionPhase.failed);
        expect(bloc.value.connection.reconnecting, isTrue);
        expect(notes.single.title, 'VPN not reconnected');
        expect(notes.single.body, 'Still trying to reconnect to T: network unreachable');

        engine.failWith = null;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(bloc.value.connection.isConnected, isTrue);
        expect(notes.map((n) => n.title), ['VPN not reconnected', 'VPN reconnected']);
      });
    });

    test('connects at launch when asked to', () async {
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
      await bloc.setConnectOnLaunch(true);
      V2rayBloc.launchConnectDelay = Duration.zero;
      final other = FakeEngine(tmp);
      final relaunched = newBloc(other);
      await relaunched.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(other.connects, hasLength(1));
      expect(relaunched.value.connection.isConnected, isTrue);
      await relaunched.dispose();
    });

    group('Iranian sites go direct', () {
      final geoip = _geoip({'IR': [5, 0, 0, 0], 'PRIVATE': [10, 0, 0, 0]});
      final geosite = _geosite({'IR': 'digikala.com', 'CATEGORY-IR': 'snapp.ir'});
      final requested = <String>[];

      http.Client server({bool badSum = false, bool githubDown = false}) => MockClient((req) async {
            requested.add(req.url.toString());
            if (githubDown && req.url.host == 'github.com') return http.Response('down', 503);
            final name = req.url.pathSegments.last;
            final file = name.startsWith('geoip-lite.dat') ? geoip : geosite;
            if (name.endsWith('.sha256sum')) {
              final sum = badSum ? '0' * 64 : sha256.convert(file).toString();
              return http.Response('$sum  ${name.replaceAll('.sha256sum', '')}\n', 200);
            }
            return http.Response.bytes(file, 200);
          });

      setUp(requested.clear);

      test('downloads and checks the lists, then routes Iranian sites direct', () async {
        httpClient = () => server(githubDown: true);
        await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
        await bloc.connect();
        await bloc.setIranDirect(true);

        expect(bloc.value.settings.iranDirect, isTrue);
        expect(bloc.iranRulesPresent, isTrue);
        expect(bloc.value.iranRules.updatedAt, isNotNull);
        expect(bloc.value.iranRules.error, isNull);
        expect(requested.any((u) => u.startsWith('https://cdn.jsdelivr.net/')), isTrue,
            reason: 'falls back to jsDelivr when GitHub is unreachable');
        expect(File('${tmp.path}/iran-geoip.dat').existsSync(), isTrue);

        final rules = engine.connects.last.rules;
        expect(rules.domains, contains('ext:iran-geosite.dat:ir'));
        expect(rules.ips, contains('ext:iran-geoip.dat:ir'));

        await bloc.setIranDirect(false);
        expect(engine.connects.last.rules.domains, isNot(contains('ext:iran-geosite.dat:ir')));
      });

      test('a list that fails its checksum is refused and the switch flips back', () async {
        httpClient = () => server(badSum: true);
        await bloc.setIranDirect(true);
        expect(bloc.value.settings.iranDirect, isFalse);
        expect(bloc.iranRulesPresent, isFalse);
        expect(bloc.value.iranRules.error, contains('checksum mismatch'));
      });
    });
  });
}
