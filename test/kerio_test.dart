// Kerio is optional: until its address, username and password are all saved
// (a fresh install only has the default address) the login and balance checks
// must not send anything, and a failing server shows the "--" balance instead
// of throwing. Any uncaught error from those checks fails the test.

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/bloc.dart';
import 'package:ir_net/data/kerio.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/utils/kerio.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _gb = 1024 * 1024 * 1024;

void main() {
  late List<http.Request> requests;
  late MockClientHandler server;

  setUpAll(() {
    // AppBloc creates a system-tray window handle on construction.
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
    // Only once: AppSharedPreferences keeps the first instance it gets.
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async {
    await (await SharedPreferences.getInstance()).clear();
    await AppSharedPreferences.setKerioPreferLan(false);
    requests = [];
    server = (_) async => http.Response('', 200);
  });

  AppBloc newBloc() => AppBloc()
    ..kerioClient = () => MockClient((request) {
          requests.add(request);
          return server(request);
        });

  Future<void> saveAccount({required String ip}) async {
    await AppSharedPreferences.setKerioIP(ip);
    await AppSharedPreferences.setKerioUsername('user');
    await AppSharedPreferences.setKerioPassword('secret');
  }

  group('local-network routing', () {
    const loginPath = '/internal/dologin.php';
    const balancePath = '/lib/api/jsonrpc/';
    late List<String> routes;

    http.Client serverOn(String route, {String? failAt, bool rejected = false}) {
      return MockClient((r) async {
        routes.add('$route ${r.url.path}');
        if (r.url.path == failAt) throw http.ClientException('Network unavailable');
        if (rejected) return http.Response('Authentication failed', 403);
        if (r.url.path == loginPath) {
          return http.Response('', 302, headers: {'set-cookie': 'TOKEN_CONTROL_WEBIFACE=$route; Path=/'});
        }
        expect(r.headers['X-Token'], route);
        return http.Response('{"result":[{"result":{"quota":{"month":{"value":"10","up":"3","down":"2"}}}}]}', 200);
      });
    }

    setUp(() async {
      await saveAccount(ip: '172.18.18.1:4080');
      await AppSharedPreferences.setKerioPreferLan(true);
      routes = [];
    });

    test('a successful LAN session never starts the ordinary client', () async {
      final result = await KerioUtils.getAccountBalance(
        localClient: (uri) {
          expect(uri.authority, '172.18.18.1:4080');
          return serverOn('lan');
        },
        client: () => fail('Unexpected fallback'),
      );
      expect(result?.remaining, 5);
      expect(routes, ['lan $loginPath', 'lan $balancePath']);
    });

    test('blocked LAN login retries once through the original client', () async {
      await KerioUtils.login(localClient: (_) => serverOn('lan', failAt: loginPath), client: () => serverOn('usual'));
      expect(routes, ['lan $loginPath', 'usual $loginPath']);
    });

    test('a lost LAN after login gets a fresh session on the old route', () async {
      final result = await KerioUtils.getAccountBalance(
          localClient: (_) => serverOn('lan', failAt: balancePath), client: () => serverOn('usual'));
      expect(result?.remaining, 5);
      expect(routes, ['lan $loginPath', 'lan $balancePath', 'usual $loginPath', 'usual $balancePath']);
    });

    test('an unrelated page answering on the LAN falls back to Kerio', () async {
      final result = await KerioUtils.getAccountBalance(
        localClient: (_) => MockClient((r) async {
          routes.add('portal ${r.url.path}');
          return http.Response('<html>Wi-Fi sign-in</html>', 200);
        }),
        client: () => serverOn('usual'),
      );
      expect(result?.remaining, 5);
      expect(routes, ['portal $loginPath', 'usual $loginPath', 'usual $balancePath']);
    });

    test('a reachable server rejecting the account does not repeat the login', () async {
      final result = await KerioUtils.getAccountBalance(
          localClient: (_) => serverOn('lan', rejected: true), client: () => fail('Unexpected fallback'));
      expect(result, isNull);
      expect(routes, ['lan $loginPath']);
    });

    test('Kerio login failure redirect does not retry the password', () async {
      final result = await KerioUtils.getAccountBalance(
        localClient: (_) => MockClient((r) async {
          routes.add('lan ${r.url.path}');
          return http.Response('', 302, headers: {'location': '/login/?reason=failure'});
        }),
        client: () => fail('Unexpected fallback'),
      );
      expect(result, isNull);
      expect(routes, ['lan $loginPath']);
    });

    test('both routes unavailable retains the ordinary failure result', () async {
      final result = await KerioUtils.getAccountBalance(
          localClient: (_) => serverOn('lan', failAt: loginPath), client: () => serverOn('usual', failAt: loginPath));
      expect(result, isNull);
      expect(routes, ['lan $loginPath', 'usual $loginPath']);
    });

    test('disabled or unsupported uses the original client directly', () async {
      await KerioUtils.login(localClient: (_) => null, client: () => serverOn('usual'));
      await AppSharedPreferences.setKerioPreferLan(false);
      await KerioUtils.login(localClient: (_) => fail('Unexpected LAN client'), client: () => serverOn('usual'));
      expect(routes, ['usual $loginPath', 'usual $loginPath']);
    });
  });

  group('sends no Kerio requests and shows "--"', () {
    test('on a fresh install (no username or password)', () async {
      await AppSharedPreferences.setKerioIP('172.18.18.1:4080'); // main.dart's default
      final bloc = newBloc();

      bloc.onKerioLoginClick();

      expect(await bloc.kerioBalance.first, same(KerioBalance.none));
      expect(requests, isEmpty);
    });

    test('with a blank address', () async {
      await saveAccount(ip: '  ');
      final bloc = newBloc();

      bloc.onKerioLoginClick();

      expect(await bloc.kerioBalance.first, same(KerioBalance.none));
      expect(requests, isEmpty);
    });
  });

  test('shows the balance, then "--" once the server fails', () async {
    await saveAccount(ip: '172.18.18.1:4080');
    server = (request) async => request.url.path == '/internal/dologin.php'
        ? http.Response('', 200, headers: {
            'set-cookie': 'TOKEN_CONTROL_WEBIFACE=t0k3n; path=/, SESSION_CONTROL_WEBIFACE=s1; path=/',
          })
        : http.Response(
            jsonEncode({
              'result': [
                {
                  'result': {
                    'quota': {
                      'month': {'value': '${10 * _gb}', 'down': '${_gb * 3 ~/ 4}', 'up': '${_gb ~/ 4}'},
                    },
                  },
                },
              ],
            }),
            200);
    final bloc = newBloc();

    bloc.onKerioLoginClick();

    final balance = await bloc.kerioBalance.first;
    expect(balance.total, 10 * _gb);
    expect(balance.remaining, 9 * _gb);
    expect(requests.map((r) => r.url.toString()), [
      'http://172.18.18.1:4080/internal/dologin.php', // the login itself
      'http://172.18.18.1:4080/internal/dologin.php', // the balance check's session
      'http://172.18.18.1:4080/lib/api/jsonrpc/',
    ]);
    expect(requests.first.bodyFields, {'kerio_username': 'user', 'kerio_password': 'secret'});
    expect(requests.last.headers['X-Token'], 't0k3n');

    server = (_) async => throw http.ClientException('Connection refused');
    final next = bloc.kerioBalance.skip(1).first; // skips the balance shown now

    bloc.onKerioLoginClick();

    expect(await next, same(KerioBalance.none));
  });
}
