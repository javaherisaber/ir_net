// The monitored sites in AppBloc: removing sites, the tray's "Leaked", and
// the one retry right after a network or VPN switch.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/bloc.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_server.dart';
import 'package:ir_net/utils/leak_checker.dart';
import 'package:ir_net/utils/quality_monitor.dart';
import 'package:ir_net/utils/service_checker.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/quality_seed.dart';
import 'support/v2ray_fakes.dart';

const _down = LeakCheckResult.failed(LeakFailure(LeakFailureKind.network, 'Network error', '', 'reset'));

void main() {
  late AppBloc bloc;
  late Directory assets;
  late _FakeLeakChecker checker;
  late List<LeakItem> shown;

  /// The tray icon's tooltip (desktops).
  String? tray;
  final desktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  setUpAll(() {
    // Only once: AppSharedPreferences keeps the first instance it gets.
    AppSharedPreferences.resetCache();
    SharedPreferences.setMockInitialValues({'flutter.kerioAutoLogin': false});
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/app_window'), (_) async => null);
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/menu_manager'), (_) async => true);
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/tray'), (call) async {
      final args = call.arguments;
      if (args is Map && args['tooltip'] is String) tray = args['tooltip'] as String;
      return true;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['wifi']);
  });

  setUp(() async {
    tray = null;
    shown = [];
    for (final url in await AppSharedPreferences.leakChecklist) {
      await AppSharedPreferences.removeFromLeakChecklist(url);
    }
    assets = Directory.systemTemp.createTempSync('irnet_leaks');
    checker = _FakeLeakChecker();
    bloc = AppBloc()
      ..leakChecker = checker
      ..kerioClient = (() => MockClient((_) async => http.Response('', 200)))
      ..services = ServiceMonitor(proxy: () => null, services: const [])
      ..speed = SpeedTestBloc(proxy: () => null, engine: (_) => _NoSpeedTest())
      ..quality = QualityBloc(
          monitor: QualityMonitor(udp: ScriptedProber((_) => 50), http: ScriptedProber((_) => 50)),
          database: () => throw UnimplementedError(),
          callTester: InstantCallTester())
      ..v2ray = V2rayBloc(engine: FakeEngine(assets))
      ..ipLookupClient = () => MockClient((request) async {
            if (request.url.host == 'api.ipify.org') return http.Response('5.160.1.1', 200);
            return http.Response(
                jsonEncode({'query': '5.160.1.1', 'country': 'Iran', 'countryCode': 'IR'}), 200);
          });
    await bloc.initSystemTray();
    final sub = bloc.leakChecklist.listen((items) => shown = items);
    addTearDown(() {
      sub.cancel();
      assets.deleteSync(recursive: true);
    });
  });

  /// Lets everything in flight get as far as it can.
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

  Future<void> add(String url) async {
    bloc.onLeakInputChanged(url);
    bloc.onAddLeakItemClick();
    await settle();
  }

  Future<void> waitFor(bool Function() done, String what) async {
    for (var i = 0; !done(); i++) {
      if (i > 500) fail('$what never happened');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test('removing the failed sites takes the tray\'s "Leaked" away, down to no sites at all', () async {
    checker.answer = (url) async => url.contains('bad') ? _down : const LeakCheckResult.reachable(20);
    await add('https://bad.example');
    await add('https://good.example');
    expect(shown.map((e) => e.status), [LeakStatus.failed, LeakStatus.passed]);

    bloc.onRefreshButtonClick(); // finds the country, which the tray shows
    if (desktop) await waitFor(() => tray == 'IRNet: Iran (Leaked!)', 'the leaked tray');

    bloc.onDeleteLeakItemClick(shown.first);
    await settle();
    expect(shown.map((e) => e.url), ['https://good.example']);
    expect(shown.single.status, LeakStatus.passed, reason: 'the other site keeps its result');
    if (desktop) expect(tray, 'IRNet: Iran');

    bloc.onDeleteLeakItemClick(shown.single);
    await settle();
    expect(shown, isEmpty);
    expect(await AppSharedPreferences.leakChecklist, isEmpty);
    if (desktop) expect(tray, 'IRNet: Iran');
  });

  test('a site removed while its check runs doesn\'t flag a leak', () async {
    bloc.onRefreshButtonClick();
    if (desktop) await waitFor(() => tray == 'IRNet: Iran', 'the tray');
    final pending = Completer<LeakCheckResult>();
    checker.answer = (_) => pending.future;
    await add('https://slow.example');
    expect(shown.single.status, LeakStatus.loading);

    bloc.onDeleteLeakItemClick(shown.single);
    await settle();
    pending.complete(_down);
    await settle();
    expect(shown, isEmpty);
    if (desktop) expect(tray, 'IRNet: Iran');
  });

  test('a failure is retried only right after a switch, also one made during the check', () async {
    checker.answer = (_) async => _down;
    await add('https://a.example');
    expect(checker.retried, [false]);

    final pending = Completer<LeakCheckResult>();
    checker.answer = (_) => pending.future;
    await add('https://b.example');
    await bloc.onConnectivityChanged([ConnectivityResult.none]); // the switch
    pending.complete(_down);
    await settle();
    expect(checker.retried, [false, true]);

    checker.answer = (_) async => _down;
    await add('https://c.example');
    expect(checker.retried, [false, true, true]);
  });
}

class _FakeLeakChecker extends LeakChecker {
  Future<LeakCheckResult> Function(String url) answer = (_) async => const LeakCheckResult.reachable(20);

  /// For each failed first try: whether the app asked for the retry.
  final retried = <bool>[];

  @override
  Future<LeakCheckResult> check(String url,
      {String? proxy, bool Function()? retry, String? Function()? retryProxy}) async {
    final result = await answer(url);
    if (result.failure != null) retried.add(retry?.call() ?? false);
    return result;
  }
}

class _NoSpeedTest extends SpeedTestEngine {
  @override
  Future<ServerProbe> probe(SpeedServer server, {int samples = 2, SpeedCancelToken? cancel}) async =>
      throw const SpeedTestCancelled();
}
