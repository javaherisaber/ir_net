// The Connection section's address and location: they must be those of the
// route IRNet uses now, never left over from before the network, the VPN or
// the proxy changed, whatever order the lookups finish in.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/bloc.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_server.dart';
import 'package:ir_net/ui/connection_widgets.dart';
import 'package:ir_net/utils/quality_monitor.dart';
import 'package:ir_net/utils/service_checker.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/quality_seed.dart';
import 'support/v2ray_fakes.dart';

const _home = '5.160.1.1', _vpn = '45.76.91.5';
const _places = {
  _home: {'query': _home, 'country': 'Iran', 'countryCode': 'IR', 'city': 'Tehran', 'isp': 'Home ISP'},
  _vpn: {'query': _vpn, 'country': 'Germany', 'countryCode': 'DE', 'city': 'Frankfurt', 'isp': 'VPN host'},
};

void main() {
  late AppBloc bloc;
  late Directory assets;

  /// The lookups started so far; each waits until the test answers it with an
  /// address or an error.
  late List<Completer<String>> lookups;

  /// What the Connection section shows now.
  late ConnectionInfo shown;

  /// The tray icon's tooltip (desktops).
  String? tray;

  /// The Google pings sent so far, and how the next ones go: null gets an
  /// answer, otherwise it is thrown.
  late int pings;
  Exception? pingFails;

  /// What connectivity_plus says the network is.
  var network = ['wifi'];
  /// ip-api.com answers 429 (rate-limited) while true, so geojs.io answers.
  var ipApiDown = false;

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
        const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => network);
  });

  setUp(() async {
    lookups = [];
    tray = null;
    pings = 0;
    pingFails = null;
    network = ['wifi'];
    ipApiDown = false;
    assets = Directory.systemTemp.createTempSync('irnet_lookup');
    final current = bloc = AppBloc();
    bloc
      ..kerioClient = (() => MockClient((_) async => http.Response('', 200)))
      ..services = ServiceMonitor(proxy: () => null, services: const [])
      ..speed = SpeedTestBloc(proxy: () => null, engine: (_) => _NoSpeedTest())
      ..quality = QualityBloc(
          monitor: QualityMonitor(udp: ScriptedProber((_) => 50), http: ScriptedProber((_) => 50)),
          database: () => throw UnimplementedError(),
          callTester: InstantCallTester())
      ..v2ray = V2rayBloc(engine: FakeEngine(assets))
      ..ipLookupClient = (() => MockClient((request) async {
            if (request.url.host == 'api.ipify.org') {
              final lookup = Completer<String>();
              lookups.add(lookup);
              return http.Response(await lookup.future, 200);
            }
            if (request.url.host == 'ip-api.com') {
              if (ipApiDown) return http.Response('', 429);
              return http.Response(jsonEncode(_places[request.url.pathSegments.last]), 200);
            }
            if (request.url.host == 'get.geojs.io') {
              final place = _places[request.url.pathSegments.last.replaceAll('.json', '')];
              if (place == null) return http.Response('[]', 200);
              return http.Response(
                  jsonEncode({
                    'ip': place['query'],
                    'country': place['country'],
                    'country_code': place['countryCode'],
                    'city': place['city'],
                    'organization_name': place['isp'],
                  }),
                  200);
            }
            throw SocketException('Failed host lookup: ${request.url.host}');
          }))
      ..pingClient = (() => MockClient((_) async {
            if (!identical(bloc, current)) throw const SocketException('an earlier test\'s');
            pings++;
            if (pingFails != null) throw pingFails!;
            return http.Response('', 200);
          }))
      ..recheckDelays = const [
        Duration(milliseconds: 150),
        Duration(milliseconds: 150),
        Duration(milliseconds: 300),
        Duration(milliseconds: 600),
      ];
    // The tray takes changes once its icon is in, as after initialize().
    await bloc.initSystemTray();
    shown = const ConnectionInfo();
    final sub = bloc.ipLookupResult.listen((json) => shown = ConnectionInfo.fromJson(json));
    addTearDown(() async {
      // Ends its rechecks: the route is new.
      await bloc.onConnectivityChanged([ConnectivityResult.none]);
      sub.cancel();
      assets.deleteSync(recursive: true);
    });
  });

  /// Lets everything in flight get as far as it can.
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

  /// Waits for the app to start lookup number [n]. Reading the proxy settings
  /// before it starts a real process on Windows.
  Future<Completer<String>> lookup(int n) async {
    for (var i = 0; lookups.length < n; i++) {
      if (i > 500) fail('Lookup $n never started');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return lookups[n - 1];
  }

  Future<void> showHome() async {
    bloc.onRefreshButtonClick();
    (await lookup(1)).complete(_home);
    await settle();
    expect(shown.ip, _home);
    expect(shown.country, 'Iran');
  }

  test('going offline drops the address and location', () async {
    await showHome();
    await bloc.onConnectivityChanged([ConnectivityResult.none]);
    await settle();
    expect(shown.hasData, isFalse);
    expect(shown.ip, isNull);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      expect(tray, 'IRNet: OFFLINE');
      bloc.onSysTrayIconSettingChanged();
      await settle();
      expect(tray, 'IRNet: OFFLINE', reason: 'the old country doesn\'t come back');
    }

    unawaited(bloc.onConnectivityChanged([ConnectivityResult.wifi]));
    (await lookup(2)).complete(_home);
    await settle();
    expect(shown.ip, _home);
  });

  test('a VPN change drops them at once, and an answer from before it stays out', () async {
    await showHome();
    bloc.onRefreshButtonClick();
    final before = await lookup(2);

    bloc.onVpnChanged();
    await settle();
    expect(shown.hasData, isFalse, reason: 'where the VPN comes out isn\'t known yet');

    final after = await lookup(3);
    before.complete(_home);
    await settle();
    expect(shown.hasData, isFalse, reason: 'asked for before the VPN connected');

    after.complete(_vpn);
    await settle();
    expect(shown.ip, _vpn);
    expect(shown.country, 'Germany');
  });

  test('an answer that comes after a later lookup\'s is dropped', () async {
    await showHome();
    bloc.onRefreshButtonClick();
    final slow = await lookup(2);
    bloc.onRefreshButtonClick();
    (await lookup(3)).complete(_vpn);
    await settle();
    expect(shown.ip, _vpn);

    slow.complete(_home);
    await settle();
    expect(shown.ip, _vpn);
  });

  test('one failed lookup is a hiccup, a second drops them', () async {
    await showHome();
    bloc.onRefreshButtonClick();
    (await lookup(2)).completeError(const SocketException('Failed host lookup'));
    await settle();
    expect(shown.ip, _home);

    bloc.onRefreshButtonClick();
    (await lookup(3)).completeError(const SocketException('Failed host lookup'));
    await settle();
    expect(shown.hasData, isFalse);

    bloc.onRefreshButtonClick();
    (await lookup(4)).complete(_home);
    await settle();
    expect(shown.ip, _home);
  });

  // Issue #3: a slow or busy line must not look like a broken one.
  group('the tray', () {
    final desktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;

    /// A monitor that last saw the line work ([up]) or nothing get through.
    Future<void> monitorSees({required bool up}) async {
      final monitor = QualityMonitor(
        udp: ScriptedProber((_) => up ? 50 : null),
        http: ScriptedProber((_) => up ? 50 : null),
        interval: const Duration(hours: 1),
      );
      bloc.quality = QualityBloc(
          monitor: monitor, database: () => throw UnimplementedError(), callTester: InstantCallTester());
      monitor.start(); // its first tick
      await monitor.runTick();
      addTearDown(monitor.stop);
      expect(bloc.quality.linkDown, !up);
    }

    /// A lookup that fails, as on a line too busy to answer in time.
    Future<void> lookupTimesOut(int n) async {
      bloc.onRefreshButtonClick();
      (await lookup(n)).completeError(TimeoutException('slow line'));
      await settle();
    }

    test('keeps the country after one failed lookup', () async {
      await showHome();
      expect(tray, 'IRNet: Iran');
      await lookupTimesOut(2);
      expect(tray, 'IRNet: Iran');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(pings, 1, reason: 'one recheck, which got through');
      expect(tray, 'IRNet: Iran');
      expect(shown.ip, _home);
    }, skip: !desktop);

    test('shows "Network error" after a second failure, and the country once a check gets through', () async {
      await showHome();
      pingFails = TimeoutException('slow line');
      await lookupTimesOut(2);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(tray, 'IRNet: Network error', reason: 'the lookup and the recheck failed; monitoring is off');

      // Other icon updates (a leak check, a setting) leave the error up.
      bloc.onSysTrayIconSettingChanged();
      await settle();
      expect(tray, 'IRNet: Network error');

      pingFails = null;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(tray, 'IRNet: Iran');
    }, skip: !desktop);

    test('keeps the country while the quality monitor still gets through', () async {
      await monitorSees(up: true);
      await showHome();
      pingFails = TimeoutException('slow line');
      await lookupTimesOut(2);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(pings, greaterThanOrEqualTo(2));
      expect(tray, 'IRNet: Iran', reason: 'slow, not down');
    }, skip: !desktop);

    test('shows "Network error" when the quality monitor sees nothing get through', () async {
      await monitorSees(up: false);
      await showHome();
      pingFails = const SocketException('Connection timed out');
      await lookupTimesOut(2);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(tray, 'IRNet: Network error');
    }, skip: !desktop);

    test('a ping that times out rechecks less and less often, not every few seconds', () async {
      await showHome();
      pingFails = TimeoutException('slow line');
      await lookupTimesOut(2);
      // Rechecks at about 150, 300, 600 and 1200 ms after the lookup failed.
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(pings, inInclusiveRange(2, 4));
      expect(tray, 'IRNet: Network error');

      // Going offline ends the rechecks; the route is new.
      await bloc.onConnectivityChanged([ConnectivityResult.none]);
      final before = pings;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(pings, before);
    }, skip: !desktop);

    test('says OFFLINE without a network, and leaves the rechecking to its return', () async {
      await showHome();
      pingFails = const SocketException('Network is unreachable');
      network = ['none'];
      await lookupTimesOut(2);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(tray, 'IRNet: OFFLINE');
      final before = pings;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(pings, before, reason: 'no rechecks while offline');
    }, skip: !desktop);
  });

  test('ip-api.com down: geojs.io says where the traffic comes out', () async {
    ipApiDown = true;
    await showHome();
    expect(shown.countryCode, 'IR');
    expect(vpnStateOf(shown), VpnState.exposed);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) expect(tray, 'IRNet: Iran');

    bloc.onVpnChanged();
    (await lookup(2)).complete(_vpn);
    await settle();
    expect(shown.ip, _vpn);
    expect(shown.isp, 'VPN host');
    expect(vpnStateOf(shown), VpnState.protected);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) expect(tray, 'IRNet: Germany');
  });
}

class _NoSpeedTest extends SpeedTestEngine {
  @override
  Future<ServerProbe> probe(SpeedServer server, {int samples = 2, SpeedCancelToken? cancel}) async =>
      throw const SpeedTestCancelled();
}
