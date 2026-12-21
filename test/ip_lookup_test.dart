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
        const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['wifi']);
  });

  setUp(() async {
    lookups = [];
    tray = null;
    ipApiDown = false;
    assets = Directory.systemTemp.createTempSync('irnet_lookup');
    bloc = AppBloc()
      ..kerioClient = (() => MockClient((_) async => http.Response('', 200)))
      ..services = ServiceMonitor(proxy: () => null, services: const [])
      ..speed = SpeedTestBloc(proxy: () => null, engine: (_) => _NoSpeedTest())
      ..quality = QualityBloc(
          monitor: QualityMonitor(udp: ScriptedProber((_) => 50), http: ScriptedProber((_) => 50)),
          database: () => throw UnimplementedError(),
          callTester: InstantCallTester())
      ..v2ray = V2rayBloc(engine: FakeEngine(assets))
      ..ipLookupClient = () => MockClient((request) async {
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
          });
    // The tray takes changes once its icon is in, as after initialize().
    await bloc.initSystemTray();
    shown = const ConnectionInfo();
    final sub = bloc.ipLookupResult.listen((json) => shown = ConnectionInfo.fromJson(json));
    addTearDown(() {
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
