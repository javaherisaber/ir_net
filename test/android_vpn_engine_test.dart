import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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

  void report(String state, {bool revoked = false}) => sink.success({
        'state': state,
        'duration': '00:00:01',
        'uploadSpeed': 0,
        'downloadSpeed': 0,
        'upload': 0,
        'download': 0,
        'revoked': revoked,
      });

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
    engine = AndroidVpnEngine(store);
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

  test('the error says what Android said', () {
    expect(AndroidVpnEngine.killedReason('crash'), 'The VPN core crashed');
    expect(AndroidVpnEngine.killedReason('anr'), 'The VPN core stopped responding');
    expect(AndroidVpnEngine.killedReason(null), 'The VPN\'s process was killed');
  });
}
