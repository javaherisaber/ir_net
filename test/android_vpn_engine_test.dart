import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_v2ray/flutter_v2ray.dart';
import 'package:ir_net/v2ray/models.dart';
import 'package:ir_net/v2ray/share/share_config.dart';
import 'package:ir_net/v2ray/share/wg_keys.dart';
import 'package:ir_net/v2ray/share_link.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// AndroidVpnEngine against mocked channels: the VPN service's status
/// reports (VpnStatusStream.kt), the plugin, and the check for the VPN's
/// process (VpnProcess.kt).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const statusChannel = EventChannel('ir_net/vpn_status');
  const nativeChannel = MethodChannel('ir_net/xray');
  const pluginChannel = MethodChannel('flutter_v2ray');
  const pluginStatusChannel = EventChannel('flutter_v2ray/status');

  late MockStreamHandlerEventSink sink;

  /// What the process check answers, and what it was asked.
  late Future<Object?> Function() process;
  late List<Map<Object?, Object?>?> asked;

  late V2rayStore store;
  late AndroidVpnEngine engine;
  late List<EngineEvent> events;

  void report(String state,
          {bool revoked = false, String? session, String? refused, bool joining = false, String? stopError}) =>
      sink.success({
        'state': state,
        'duration': '00:00:01',
        'uploadSpeed': 0,
        'downloadSpeed': 0,
        'upload': 0,
        'download': 0,
        'revoked': revoked,
        'joining': joining,
        'stopError': stopError,
        'session': session,
        'refused': refused,
      });

  /// A config for a VPN shared over the sharing phone's own hotspot.
  V2rayProfile shared(String hostId) => ShareLinkParser.parse(ShareConfig.clientLink(
        privateKey: WgKeys.generate().privateKey,
        hostId: hostId,
        hostName: 'Galaxy J7',
        address: '10.250.77.3',
        endpointHost: '192.168.43.1',
        port: 17820,
        hotspot: true,
        wifi: const ShareWifi(ssid: 'AndroidShare_5521', pass: 'q7w8e9r0t1'),
      ));

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  List<EngineStopped> stops() => events.whereType<EngineStopped>().toList();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AndroidVpnEngine.statusSilence = const Duration(milliseconds: 50);
    asked = [];
    process = () async => {'state': 'running'};
    messenger.setMockStreamHandler(
        statusChannel, MockStreamHandler.inline(onListen: (_, events) => sink = events));
    messenger.setMockMethodCallHandler(pluginChannel, (_) async => null);
    messenger.setMockStreamHandler(pluginStatusChannel, MockStreamHandler.inline(onListen: (_, __) {}));
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method != 'vpnProcess') return null;
      asked.add(call.arguments as Map?);
      return process();
    });

    // A VPN already running when the app starts: it reports in and the
    // engine picks it back up.
    store = V2rayStore();
    await store.saveRecovery({'profileId': 'p1', 'httpProxy': 'irnet:pw@127.0.0.1:10809', 'udpProxy': '127.0.0.1:10808'});
    engine = AndroidVpnEngine(store, plugin: _Plugin());
    events = [];
    engine.events.listen(events.add);
    await engine.recover();
    report('CONNECTED');
    await wait(10);
    expect(events.whereType<EngineResumed>(), hasLength(1));
  });

  tearDown(() async {
    await engine.disconnect();
    AndroidVpnEngine.statusSilence = const Duration(seconds: 6);
    messenger.setMockStreamHandler(statusChannel, null);
    messenger.setMockMethodCallHandler(pluginChannel, null);
    messenger.setMockStreamHandler(pluginStatusChannel, null);
    messenger.setMockMethodCallHandler(nativeChannel, null);
  });

  test('a VPN process Android killed is reported stopped, so the app starts it again', () async {
    process = () async => {'state': 'killed', 'reason': 'memory'};
    await wait(120);
    final stopped = stops().single;
    expect(stopped.revoked, isFalse, reason: 'a stop that isn\'t a revoke is retried');
    expect(stopped.error, 'Android closed the VPN to free memory');
    expect(asked.single!['since'], isA<int>(), reason: 'only this connection\'s process counts');
    expect(await store.loadRecovery(), isNull);
    expect(await engine.probe(), isFalse);

    await wait(120);
    expect(asked, hasLength(1), reason: 'looked for once, then left to the restart');
  });

  test('a VPN that keeps reporting is never looked for', () async {
    process = () async => {'state': 'killed'};
    for (var i = 0; i < 10; i++) {
      report('CONNECTED');
      await wait(20);
    }
    expect(asked, isEmpty);
    expect(stops(), isEmpty);
  });

  test('a silent VPN whose process is still there stays on', () async {
    // Android holds broadcasts back from an app in the background.
    await wait(200);
    expect(asked.length, greaterThanOrEqualTo(2), reason: 'it keeps looking');
    expect(stops(), isEmpty);
    expect(await store.loadRecovery(), isNotNull);
  });

  test('a process that ended after its VPN was taken away waits for its own report', () async {
    // Another VPN app took over: the process stopped the VPN, then Android
    // reclaimed it, before the report of why reached IRNet.
    process = () async => {'state': 'ended'};
    await wait(150);
    expect(asked, isNotEmpty);
    expect(stops(), isEmpty);
    report('DISCONNECTED', revoked: true);
    await wait(10);
    expect(stops().single.revoked, isTrue, reason: 'so it stays off');
    final checks = asked.length;
    await wait(120);
    expect(asked, hasLength(checks));
  });

  test('a report during the check outweighs it', () async {
    final answer = Completer<Object?>();
    process = () => answer.future;
    await wait(70);
    expect(asked, hasLength(1));
    report('CONNECTED');
    await wait(10);
    answer.complete({'state': 'killed'});
    await wait(10);
    expect(stops(), isEmpty);
  });

  test('a stop asked for in IRNet is never mistaken for a kill', () async {
    process = () async => {'state': 'killed'};
    await engine.disconnect();
    await wait(120);
    expect(asked, isEmpty);
    expect(stops(), isEmpty);
  });

  test('without the check (an older build) a silent VPN is left alone', () async {
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      asked.add(call.arguments as Map?);
      throw MissingPluginException();
    });
    await wait(120);
    expect(asked, isNotEmpty);
    expect(stops(), isEmpty);
  });

  test('a VPN that stopped for good says why, so the app leaves it off', () async {
    const why = 'Can\'t reach the sharing device\'s hotspot “AndroidShare_5521”. If sharing is still on there, scan '
        'its code again.';
    report('DISCONNECTED', stopError: why);
    await wait(10);
    final stopped = stops().single;
    expect(stopped.lasting, isTrue);
    expect(stopped.revoked, isFalse);
    expect(stopped.error, why);
  });

  test('a share over its phone\'s own hotspot goes to the VPN marked for it, and a connect it gives up says why',
      () async {
    final started = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(pluginChannel, (call) async {
      if (call.method == 'startV2Ray') {
        started.add(call.arguments as Map);
        // The relay can't reach the hotspot and stops the VPN.
        scheduleMicrotask(() => report('DISCONNECTED', stopError: 'Wi-Fi is off. Turn it on to reach the sharing '
            'device\'s hotspot.'));
      }
      return null;
    });
    final host = WgKeys.generate().publicKey;
    await expectLater(
        engine.connect([shared(host)], const ConnectOptions(mode: VpnMode.proxy)),
        throwsA(isA<VpnException>()
            .having((e) => e.message, 'message', 'Wi-Fi is off. Turn it on to reach the sharing device\'s hotspot.')
            .having((e) => e.lasting, 'lasting', isTrue)));
    final config = jsonDecode(started.single['config'] as String) as Map<String, dynamic>;
    final mark = config[ShareConfig.hotspotRelayKey] as Map;
    expect((mark['ssid'], mark['pass'], mark['security']), ('AndroidShare_5521', 'q7w8e9r0t1', 'wpa2'));
    final wg = (config['outbounds'] as List).cast<Map>().singleWhere((o) => o['protocol'] == 'wireguard');
    expect(mark['tag'], wg['tag']);
    expect(stops(), isEmpty, reason: 'the connect failed; nothing was running to stop');
  });

  test('a VPN still joining its hotspot isn\'t connected yet', () async {
    var stopCalls = 0;
    messenger.setMockMethodCallHandler(pluginChannel, (call) async {
      if (call.method == 'stopV2Ray') stopCalls++;
      return null;
    });
    final profile = shared(WgKeys.generate().publicKey);
    var done = false;
    final connecting = engine.connect([profile], const ConnectOptions(mode: VpnMode.proxy)).whenComplete(() => done = true);
    await wait(20);
    report('CONNECTED', joining: true);
    await wait(20);
    expect(done, isFalse, reason: 'it runs, but nothing gets through');
    report('CONNECTED');
    await connecting;

    // Cancelled while it joins: no waiting for the hotspot to be given up.
    stopCalls = 0;
    final cancelled = engine.connect([profile], const ConnectOptions(mode: VpnMode.proxy));
    final failed = expectLater(cancelled, throwsA(isA<VpnException>().having((e) => e.lasting, 'lasting', isFalse)));
    await wait(20);
    report('CONNECTED', joining: true);
    await wait(10);
    engine.cancelConnect();
    await failed.timeout(const Duration(seconds: 1));
    expect(stopCalls, 2, reason: 'the VPN before, then this one');
    engine.cancelConnect(); // nothing to cancel
  });

  test('IRNet restarted while the VPN joins its hotspot picks it up once it\'s on it', () async {
    final again = AndroidVpnEngine(store);
    final seen = <EngineEvent>[];
    again.events.listen(seen.add);
    await again.recover();
    report('CONNECTED', joining: true);
    await wait(10);
    expect(seen.whereType<EngineResumed>(), isEmpty);
    report('CONNECTED');
    await wait(10);
    expect(seen.whereType<EngineResumed>(), hasLength(1));
    await again.disconnect();
  });

  group('changing the running VPN', () {
    final b = ShareLinkParser.parse('trojan://pw@192.0.2.2:443?security=tls&sni=b.example.com#B');
    const options = ConnectOptions(mode: VpnMode.tunnel, bypassApps: ['ir.bank']);

    /// What the plugin was told, in order: "stop", or a start's arguments.
    late List<Object?> calls;
    late void Function(Map<Object?, Object?> start) onStart;

    setUp(() {
      calls = [];
      onStart = (_) {};
      messenger.setMockMethodCallHandler(pluginChannel, (call) async {
        if (call.method == 'stopV2Ray') calls.add('stop');
        if (call.method == 'startV2Ray') {
          final start = call.arguments as Map;
          calls.add(start);
          scheduleMicrotask(() => onStart(start));
        }
        return null;
      });
    });

    tearDown(() => AndroidVpnEngine.replaceTimeout = const Duration(seconds: 30));

    String session(Map<Object?, Object?> start) => start['session'] as String;

    test('it takes the new settings over without being stopped', () async {
      onStart = (start) async {
        // The old config still reports while the new one starts.
        report('CONNECTED');
        await wait(20);
        expect((await store.loadRecovery())!['next'], isNotNull);
        report('CONNECTED', session: session(start));
      };
      final result = await engine.connect([b], options);
      expect(calls, hasLength(1), reason: 'never stopped');
      final start = calls.single as Map;
      expect(start['replace'], isTrue);
      expect(start['blocked_apps'], ['ir.bank']);
      expect(stops(), isEmpty);
      final record = (await store.loadRecovery())!;
      expect(record['httpProxy'], result.httpProxy);
      expect(record['session'], session(start));
      expect(record.containsKey('next'), isFalse);
    });

    test('a WireGuard server\'s name is looked up before the core starts', () async {
      onStart = (start) => report('CONNECTED', session: session(start));
      // The one name that needs no network.
      await engine.connect([
        ShareLinkParser.parse('wireguard://yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D@localhost:2408'
            '?publickey=xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D&address=172.16.0.2%2F32#wg')
      ], options);
      final config = jsonDecode((calls.single as Map)['config'] as String) as Map;
      expect(config['outbounds'][0]['settings']['peers'][0]['endpoint'], '127.0.0.1:2408');
    });

    test('and before the running VPN is stopped, which goes on when the name isn\'t found', () async {
      final before = await store.loadRecovery();
      await expectLater(
          engine.connect([
            // A name that can't exist.
            ShareLinkParser.parse('wireguard://yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D@not%20a%20name:2408'
                '?publickey=xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D&address=172.16.0.2%2F32#wg')
          ], const ConnectOptions(mode: VpnMode.proxy)),
          throwsA(isA<VpnChangeFailed>().having((e) => e.message, 'message', startsWith('Couldn\'t look up the server address'))));
      expect(calls, isEmpty, reason: 'neither stopped nor started');
      expect(await store.loadRecovery(), before);
    });

    test('reports of the old settings don\'t pass for the new ones', () async {
      var done = false;
      late Map<Object?, Object?> start;
      onStart = (s) => start = s;
      final change = engine.connect([b], options).then((_) => done = true);
      for (var i = 0; i < 5; i++) {
        await wait(10);
        report('CONNECTED', session: 'an older one');
      }
      expect(done, isFalse);
      report('CONNECTED', session: session(start));
      await change;
    });

    test('settings the core refuses leave the VPN on as it was', () async {
      final before = await store.loadRecovery();
      onStart = (start) => report('CONNECTED', session: 'the one before', refused: session(start));
      await expectLater(engine.connect([b], options), throwsA(isA<VpnChangeFailed>()));
      expect(calls, hasLength(1));
      expect(await store.loadRecovery(), before);
      expect(stops(), isEmpty);

      // It's still watched and still counts as on.
      report('DISCONNECTED');
      await wait(10);
      expect(stops(), hasLength(1));
    });

    test('a VPN that had gone is started the normal way', () async {
      onStart = (start) => start['replace'] == true
          ? report('DISCONNECTED', session: session(start))
          : report('CONNECTED', session: session(start));
      await engine.connect([b], options);
      expect(calls.map((c) => (c as Map)['replace']), [true, false]);
      expect(stops(), isEmpty);
    });

    test('so is one whose process Android killed meanwhile', () async {
      onStart = (start) {
        if (start['replace'] == true) {
          process = () async => {'state': 'killed'};
        } else {
          process = () async => {'state': 'running'};
          report('CONNECTED', session: session(start));
        }
      };
      await engine.connect([b], options);
      expect(calls.map((c) => (c as Map)['replace']), [true, false]);
    });

    test('one Android took away isn\'t taken back', () async {
      onStart = (_) => report('DISCONNECTED', revoked: true);
      await expectLater(engine.connect([b], options), throwsA(isA<VpnRevoked>()));
      expect(calls, hasLength(1));
      expect(await store.loadRecovery(), isNull);
    });

    test('one that hangs is restarted', () async {
      AndroidVpnEngine.replaceTimeout = const Duration(milliseconds: 60);
      onStart = (start) {
        if (start['replace'] != true) report('CONNECTED', session: session(start));
      };
      await engine.connect([b], options);
      expect(calls.map((c) => c is Map ? c['replace'] : c), [true, 'stop', false]);
    });

    test('Proxy mode has no VPN to keep up: a plain restart', () async {
      onStart = (start) => report('CONNECTED', session: session(start));
      await engine.connect([b], const ConnectOptions(mode: VpnMode.proxy));
      expect(calls.map((c) => c is Map ? c['replace'] : c), ['stop', false]);
    });

    test('a change to a share over its phone\'s hotspot stops and starts: joining it takes longer', () async {
      onStart = (start) => report('CONNECTED', session: session(start));
      await engine.connect([shared(WgKeys.generate().publicKey)], options);
      expect(calls.map((c) => c is Map ? c['replace'] : c), ['stop', false]);
    });

    test('Disconnect doesn\'t cut a change short: it ends with the VPN on, as it was or changed', () async {
      late Map<Object?, Object?> start;
      onStart = (s) => start = s;
      var done = false;
      final change = engine.connect([b], options).whenComplete(() => done = true);
      await wait(10);
      engine.cancelConnect();
      await wait(10);
      expect(done, isFalse);
      report('CONNECTED', session: session(start));
      await change;
      expect(calls, hasLength(1));
    });

    test('a shared VPN whose hotspot went while it changed is gone: the new config starts afresh', () async {
      onStart = (start) => start['replace'] == true
          ? report('DISCONNECTED', session: 'the one before', stopError: 'The sharing device\'s hotspot is gone.')
          : report('CONNECTED', session: session(start));
      await engine.connect([b], options);
      expect(calls.map((c) => (c as Map)['replace']), [true, false]);
      expect(stops(), isEmpty);
    });

    test('IRNet restarted mid-change picks up the settings the VPN ended with', () async {
      for (final (reported, proxy) in [('new', 'irnet:new@127.0.0.1:2'), ('old', 'irnet:old@127.0.0.1:1')]) {
        await store.saveRecovery({
          'profileId': 'p1', 'httpProxy': 'irnet:old@127.0.0.1:1', 'session': 'old', //
          'next': {'profileId': 'p2', 'httpProxy': 'irnet:new@127.0.0.1:2', 'session': 'new'},
        });
        final restarted = AndroidVpnEngine(store, plugin: _Plugin());
        final resumed = restarted.events.firstWhere((e) => e is EngineResumed);
        await restarted.recover();
        report('CONNECTED', session: reported);
        expect(((await resumed) as EngineResumed).session.httpProxy, proxy);
      }
    });
  });

  test('the error says what Android said', () {
    expect(AndroidVpnEngine.killedReason('crash'), 'The VPN core crashed');
    expect(AndroidVpnEngine.killedReason('anr'), 'The VPN core stopped responding');
    expect(AndroidVpnEngine.killedReason(null), 'The VPN\'s process was killed');
  });
}

/// The real one asks for the VPN permission only on Android.
class _Plugin extends FlutterV2ray {
  _Plugin() : super(onStatusChanged: (_) {});

  @override
  Future<bool> requestPermission() async => true;
}
