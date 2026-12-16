import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/notifier.dart';
import 'package:ir_net/v2ray/share/share_models.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

/// Changing the settings (or the server) of a VPN that's on: it never counts
/// as down meanwhile, which is what would send traffic around it.
void main() {
  late Directory tmp;
  late FakeEngine engine;
  late V2rayBloc bloc;
  late FakeKillSwitch killSwitch;
  late List<V2rayConnection> seen;
  final baseDelay = V2rayBloc.reconnectBaseDelay;

  Future<void> settle([int ms = 20]) => Future<void>.delayed(Duration(milliseconds: ms));
  V2rayConnection now() => bloc.value.connection;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('irnet_vpn_change');
    AppNotifier.override = (title, body, id) async {};
    engine = FakeEngine(tmp)..defaultModeValue = VpnMode.tunnel;
    killSwitch = FakeKillSwitch();
    bloc = V2rayBloc(engine: engine, killSwitch: () => killSwitch, waitForNetwork: () async {});
    await bloc.initialize();
    await bloc.importText('trojan://pw@a.example.com:443?security=tls#A');
    await bloc.importText('trojan://pw@b.example.com:443?security=tls#B');
    await bloc.connect(bloc.value.profiles.firstWhere((p) => p.name == 'A').id);
    expect(now().isConnected, isTrue);
    seen = [];
    bloc.state.listen((s) => seen.add(s.connection));
    await settle();
    seen.clear();
  });

  tearDown(() async {
    AppNotifier.override = null;
    V2rayBloc.reconnectBaseDelay = baseDelay;
    await bloc.dispose();
    await tmp.delete(recursive: true);
  });

  String idOf(String name) => bloc.value.profiles.firstWhere((p) => p.name == name).id;

  final changes = <String, Future<void> Function()>{
    'apps that skip the VPN': () => bloc.setBypassApps(['bank']),
    'only these apps': () => bloc.setOnlyApps(['chat']).then((_) => bloc.setAppsOnly(true)),
    'bypass LAN': () => bloc.setBypassLan(!bloc.value.settings.bypassLan),
    'pass-through rules': () => bloc.setRules('example.com'),
    'fragment': () => bloc.setFragment(true),
    'the mode': () => bloc.setMode(VpnMode.proxy),
    'the server': () => bloc.connect(idOf('B')),
  };
  for (final MapEntry(key: name, value: change) in changes.entries) {
    test('$name: the VPN counts as connected all the way, and takes it on', () async {
      await change();
      await settle();
      expect(seen, isNotEmpty);
      expect(seen.where((c) => !c.isConnected), isEmpty);
      expect(seen.where((c) => c.changing), isNotEmpty);
      expect(now().changing, isFalse);
      expect(now().changeError, isNull);
      expect(engine.connects, hasLength(2));
      expect(engine.disconnects, 0);
    });
  }

  test('the new settings are the ones the VPN gets', () async {
    await bloc.setBypassApps(['bank']);
    expect(engine.connects.last.options.bypassApps, ['bank']);
    await bloc.setOnlyApps(['chat']);
    expect(engine.connects, hasLength(2), reason: 'not in effect in this mode, so nothing to change');
    await bloc.setAppsOnly(true);
    expect(engine.connects.last.options.bypassApps, isEmpty);
    expect(engine.connects.last.options.onlyApps, ['chat']);
  });

  test('a setting changed while the VPN connects is applied right after', () async {
    await bloc.disconnect();
    engine.connects.clear();
    final hold = engine.hold = Completer();
    final connecting = bloc.connect();
    await settle();
    expect(now().phase, ConnectionPhase.connecting);
    final change = bloc.setBypassApps(['bank']);
    await settle();
    hold.complete();
    await Future.wait([connecting, change]);
    expect(engine.connects.map((c) => c.options.bypassApps), [
      <String>[],
      ['bank'],
    ]);
    expect(now().isConnected, isTrue);
  });

  test('several changes in a row end in one with all of them', () async {
    final hold = engine.hold = Completer();
    final all = [
      bloc.setBypassApps(['a']),
      bloc.setBypassApps(['a', 'b']),
      bloc.setBypassLan(false),
      bloc.setBypassApps(['a', 'b', 'c']),
    ];
    await settle();
    hold.complete();
    await Future.wait(all);
    expect(engine.connects.length, lessThanOrEqualTo(3), reason: 'the first connect, then at most two changes');
    expect(engine.connects.last.options.bypassApps, ['a', 'b', 'c']);
    expect(engine.connects.last.bypassLan, isFalse);
  });

  test('a change that fails leaves the VPN on as it was, and the next one applies both', () async {
    final before = now();
    engine.failWith = const VpnChangeFailed('no such file');
    await bloc.setBypassApps(['bank']);
    expect(now().isConnected, isTrue);
    expect(now().changing, isFalse);
    expect(now().since, before.since);
    expect(now().changeError, contains('no such file'));
    expect(bloc.value.settings.bypassApps, ['bank'], reason: 'kept, for the next time');
    expect(engine.disconnects, 0);

    engine.failWith = null;
    await bloc.setBypassLan(false);
    expect(engine.connects.last.options.bypassApps, ['bank']);
    expect(now().changeError, isNull);
  });

  test('a server that fails leaves the one before selected and on', () async {
    engine.failWith = const VpnChangeFailed('refused');
    await bloc.connect(idOf('B'));
    expect(now().isConnected, isTrue);
    expect(now().profileName, 'A');
    expect(bloc.value.selectedId, idOf('A'));
    expect(now().changeError, allOf(contains('B'), contains('A'), contains('refused')));
  });

  test('a config that can\'t be used doesn\'t touch the VPN', () async {
    await bloc.connect('auto:nothing');
    expect(now().isConnected, isTrue);
    expect(engine.attempts, 1);
    expect(engine.disconnects, 0);
  });

  test('a change that took the VPN down brings it back by itself', () async {
    V2rayBloc.reconnectBaseDelay = const Duration(milliseconds: 10);
    engine.failWith = const VpnException('the core died');
    final change = bloc.setBypassApps(['bank']);
    await change;
    expect(now().reconnecting, isTrue);
    engine.failWith = null;
    await settle(150);
    expect(now().isConnected, isTrue);
    expect(now().reconnecting, isFalse);
    expect(engine.connects.last.options.bypassApps, ['bank']);
  });

  test('a VPN Android took away during a change stays off', () async {
    V2rayBloc.reconnectBaseDelay = const Duration(milliseconds: 10);
    engine.failWith = const VpnRevoked('another VPN app');
    await bloc.setBypassApps(['bank']);
    engine.failWith = null;
    await settle(80);
    expect(now().isOn, isFalse);
    expect(now().reconnecting, isFalse);
    expect(engine.connects, hasLength(1));
  });

  test('the kill switch doesn\'t cut the network during a change', () async {
    await bloc.setKillSwitch(true);
    killSwitch.log.clear();
    await bloc.setBypassApps(['bank']);
    await bloc.connect(idOf('B'));
    await settle();
    expect(killSwitch.log, isEmpty);
  });

  test('Disconnect during a change still disconnects', () async {
    final hold = engine.hold = Completer();
    final change = bloc.setBypassApps(['bank']);
    await settle();
    final off = bloc.disconnect();
    hold.complete();
    await Future.wait([change, off]);
    await settle();
    expect(now().isOn, isFalse);
    expect(engine.disconnects, 1);
  });

  test('where the share entry listens is part of the connection', () async {
    engine.sharePort = 40001;
    await bloc.setBypassApps(['bank']);
    expect(now().sharePort, 40001);
    expect(bloc.share.entryPort!(), 40001);
  });

  group('the Quick Settings tile', () {
    Future<String?> saved() async => (await SharedPreferences.getInstance()).getString('v2ray.quickConnect');

    test('forgets a connection made with other settings', () async {
      await bloc.disconnect();
      await V2rayStore().saveQuickConnect({'profileId': idOf('A'), 'config': '{}'});
      await bloc.setNotify(false);
      expect(await saved(), isNotNull, reason: 'nothing to do with the connection');
      await bloc.setBypassApps(['bank']);
      expect(await saved(), isNull);
    });
  });

  group('a VPN found running at launch', () {
    Future<V2rayBloc> relaunch(FakeEngine e) async {
      final b = V2rayBloc(engine: e, killSwitch: () => null, waitForNetwork: () async {});
      addTearDown(b.dispose);
      await b.initialize();
      e.events$.add(EngineResumed(idOf('A'), const EngineSession(httpProxy: '127.0.0.1:10809', systemProxy: true)));
      await settle(60);
      return b;
    }

    test('is left alone when it has the current settings', () async {
      await settle();
      final e = FakeEngine(tmp)..defaultModeValue = VpnMode.tunnel;
      final b = await relaunch(e);
      expect(b.value.connection.isConnected, isTrue);
      expect(e.attempts, 0);
    });

    test('with VPN sharing set up, is compared once the share entry is loaded', () async {
      await bloc.disconnect();
      await bloc.dispose();
      await V2rayStore().saveShare(
          ShareSettings.fresh().copyWith(entry: (port: 34567, user: 'share', pass: 'p')).toJson());
      bloc = V2rayBloc(engine: engine, killSwitch: () => killSwitch, waitForNetwork: () async {});
      await bloc.initialize();
      await settle();
      await bloc.connect(idOf('A'));
      expect(engine.connects.last.options.shareEntry, isNotNull);
      final e = FakeEngine(tmp)..defaultModeValue = VpnMode.tunnel;
      await relaunch(e);
      expect(e.attempts, 0);
    });

    test('gets a setting IRNet was closed before applying', () async {
      engine.hold = Completer(); // never applied
      unawaited(bloc.setBypassApps(['bank']));
      await settle();
      final e = FakeEngine(tmp)..defaultModeValue = VpnMode.tunnel;
      final b = await relaunch(e);
      expect(b.value.connection.isConnected, isTrue);
      expect(e.connects.single.options.bypassApps, ['bank']);
      engine.hold!.complete();
    });
  });
}
