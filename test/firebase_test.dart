import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/firebase.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

/// Firebase (lib/utils/firebase.dart) is Android only: third_party/firebase
/// holds the plugins' Android side alone, and every call is a no-op elsewhere.
void main() {
  tearDown(Analytics.debugReset);

  test('the Firebase plugins are built into Android only', () {
    for (final name in ['firebase_core', 'firebase_analytics', 'firebase_crashlytics']) {
      final dir = 'third_party/firebase/$name';
      final pubspec = File('$dir/pubspec.yaml').readAsStringSync();
      final platforms = pubspec.substring(pubspec.indexOf('platforms:'));
      expect(RegExp(r'^      (\w+):', multiLine: true).allMatches(platforms).map((m) => m[1]), ['android'],
          reason: name);
      for (final platform in ['ios', 'macos', 'windows', 'linux', 'web']) {
        expect(Directory('$dir/$platform').existsSync(), isFalse, reason: '$name/$platform');
      }
    }
    for (final registrant in [
      'windows/flutter/generated_plugin_registrant.cc',
      'windows/flutter/generated_plugins.cmake',
      'linux/flutter/generated_plugin_registrant.cc',
      'macos/Flutter/GeneratedPluginRegistrant.swift',
    ]) {
      expect(File(registrant).readAsStringSync().toLowerCase(), isNot(contains('firebase')), reason: registrant);
    }
    // Web gets firebase_core_web alone (_flutterfire_internals imports it),
    // and nothing there calls Firebase.initializeApp.
    expect(File('pubspec.lock').readAsStringSync(), isNot(contains('firebase_analytics_web')));
  });

  test('off Android, Firebase never starts and events go nowhere', () async {
    expect(AppFirebase.supported, isFalse);
    final flutterOnError = FlutterError.onError;
    await AppFirebase.init();
    expect(AppFirebase.ready, isFalse);
    expect(FlutterError.onError, same(flutterOnError), reason: 'Sentry keeps its handlers alone');
    // Would throw MissingPluginException if they reached the plugins.
    Analytics.event('vpn_connect', {'mode': 'proxy'});
    Analytics.screen('Home');
  });

  testWidgets('screen views: the tab, named screens over it, the tab again when they close', (tester) async {
    final screens = <String>[];
    Analytics.debugLog = (name, parameters) {
      if (name == 'screen_view') screens.add(parameters['screen_name'] as String);
    };
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      navigatorObservers: [ScreenObserver()],
      home: const _Tabs(),
    ));
    Analytics.tab('VPN');

    navigator.currentState!.push(MaterialPageRoute(
      settings: const RouteSettings(name: 'QR scan'),
      builder: (_) => const Text('scanner'),
    ));
    await tester.pumpAndSettle();
    // A dialog isn't a screen.
    showDialog<void>(context: navigator.currentContext!, builder: (_) => const Text('dialog'));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    // Nor is a page without a name.
    navigator.currentState!.push(MaterialPageRoute(builder: (_) => const Text('unnamed')));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();

    expect(screens, ['Home', 'VPN', 'QR scan', 'VPN']);
  });

  group('VPN events', () {
    late Directory tmp;
    late FakeEngine engine;
    late V2rayBloc bloc;
    final events = <Map<String, Object>>[];

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('irnet_firebase');
      engine = FakeEngine(tmp);
      bloc = V2rayBloc(engine: engine);
      await bloc.initialize();
      events.clear();
      Analytics.debugLog = (name, parameters) => events.add({'event': name, ...parameters});
    });

    tearDown(() async {
      await bloc.dispose();
      await tmp.delete(recursive: true);
    });

    test('connect and disconnect report the mode and outcome, never the server', () async {
      await bloc.importText('trojan://pw@t.example.com:443#T');
      await bloc.connect();
      await bloc.disconnect();
      engine.failWith = const VpnException('Xray: boom at t.example.com');
      await bloc.connect();
      // Nothing to log: it wasn't connected.
      await bloc.disconnect();

      expect(events, [
        {'event': 'vpn_connect', 'mode': 'proxy', 'server': 'single', 'reconnect': 0, 'result': 'ok'},
        {'event': 'vpn_disconnect', 'mode': 'proxy', 'minutes': 0},
        {'event': 'vpn_connect', 'mode': 'proxy', 'server': 'single', 'reconnect': 0, 'result': 'failed'},
      ]);
    });
  });
}

class _Tabs extends StatefulWidget {
  const _Tabs();

  @override
  State<_Tabs> createState() => _TabsState();
}

class _TabsState extends State<_Tabs> {
  @override
  void initState() {
    super.initState();
    Analytics.tab('Home');
  }

  @override
  Widget build(BuildContext context) => const Text('tabs');
}
