// Renders the VPN sharing screens (the Share tab, Add a device, joining
// another device's VPN) and fails on layout overflow.
//
// Set IRNET_SCREENSHOTS=/some/dir to also save PNGs of each state:
//   IRNET_SCREENSHOTS=/tmp/shots flutter test test/vpn_share_ui_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/ui/vpn_widgets.dart';
import 'package:ir_net/utils/physical_link.dart';
import 'package:ir_net/v2ray/share/share_config.dart';
import 'package:ir_net/v2ray/share/share_controller.dart';
import 'package:ir_net/v2ray/share/share_host.dart';
import 'package:ir_net/v2ray/share/share_models.dart';
import 'package:ir_net/v2ray/share/share_pairing.dart';
import 'package:ir_net/v2ray/share/wg_keys.dart';
import 'package:ir_net/v2ray/v2ray_store.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

/// Reports what it runs, as the real hosts do.
class _Host extends ShareHost {
  ShareHostStatus current = const ShareHostStatus();
  final _changes = StreamController<ShareHostStatus>.broadcast();

  void _set(ShareHostStatus s) => _changes.add(current = s);

  @override
  Future<void> run(ShareRunSpec spec) async => _set(ShareHostStatus(running: true, vpnOn: spec.vpnOn));

  @override
  Future<void> stop() async => _set(const ShareHostStatus());

  @override
  Future<void> setPairing(DateTime? until) async {}

  @override
  Future<ShareHostStatus> status() async => current;

  @override
  Stream<ShareHostStatus> get statusChanges => _changes.stream;

  @override
  Future<String> deviceName() async => 'Galaxy S25';

  @override
  bool get canOpenHotspotSettings => true;
}

const _hotspot = ShareAddress(address: '192.168.43.1', interface: 'ap0', label: 'Hotspot', hotspot: true);

const _ownWifi = ShareWifi(ssid: 'AndroidShare_5521', pass: 'q7w8e9r0t1');

/// Android: IRNet's own hotspot ([hotspot] whenever sharing runs), and
/// joining another phone's, which waits until the test answers.
class _PhoneHost extends _Host {
  ShareHotspotStatus hotspot = const ShareHotspotStatus(state: 'on', wifi: _ownWifi);
  HotspotAccess access = const HotspotAccess(permission: 'granted');
  HotspotAccess? onRequest;
  final joins = <Completer<WifiJoin>>[];
  final releases = <bool>[];

  /// The share service tells what the hotspot does now.
  void report(ShareHotspotStatus value) {
    hotspot = value;
    _set(ShareHostStatus(running: current.running, vpnOn: current.vpnOn, hotspot: value));
  }

  @override
  Future<void> run(ShareRunSpec spec) async =>
      _set(ShareHostStatus(running: true, vpnOn: spec.vpnOn, hotspot: spec.hotspot ? hotspot : const ShareHotspotStatus()));

  @override
  bool get ownHotspot => true;

  @override
  Future<HotspotAccess?> hotspotAccess({bool request = false}) async {
    if (request && onRequest != null) access = onRequest!;
    return access;
  }

  @override
  bool get canJoinWifi => true;

  @override
  Future<WifiJoin> joinWifi(ShareWifi wifi, {List<String> targets = const []}) {
    final c = Completer<WifiJoin>();
    joins.add(c);
    return c.future;
  }

  @override
  Future<void> releaseWifi({bool forget = true}) async => releases.add(forget);
}

/// This device's addresses are made up, not the test machine's.
class _Share extends ShareController {
  _Share({
    required super.store,
    required super.vpnConnected,
    required super.host,
    required super.links,
    required super.finder,
    required super.pairingClient,
  }) : super(reconnectVpn: () async {}, pairPort: 0);

  @override
  Future<List<ShareAddress>> addresses() async => const [_hotspot];
}

/// Pairing with another device: waits until the test answers.
class _Client extends PairingClient {
  final pending = <Completer<PairingGrant>>[];

  @override
  Future<PairingGrant> pair(InternetAddress host, String code,
      {required String name, required String publicKey, int? port}) {
    final c = Completer<PairingGrant>();
    pending.add(c);
    return c.future;
  }
}

class _Finder extends ShareFinder {
  _Finder(this.devices);
  final List<FoundShare> devices;

  @override
  Future<List<FoundShare>> find(
          {String? hostId, List<InternetAddress> targets = const [], Duration wait = const Duration(milliseconds: 1200)}) async =>
      devices.where((d) => hostId == null || d.hostId == hostId).toList();
}

class _NoLinks extends PhysicalLinkReader {
  @override
  Future<PhysicalLink?> read() async => null;
}

Future<void> _loadFonts() async {
  Future<ByteData> file(String path) async => ByteData.sublistView(await File(path).readAsBytes());
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
  await (FontLoader(AppFonts.ui)..addFont(file('assets/fonts/SpaceGrotesk.ttf'))).load();
  await (FontLoader(AppFonts.mono)..addFont(file('assets/fonts/JetBrainsMono.ttf'))).load();
  final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(file(icons.path))).load();
}

Future<void> _shot(WidgetTester tester, String name) async {
  final dir = Platform.environment['IRNET_SCREENSHOTS'];
  if (dir == null) return;
  await tester.runAsync(() async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('shot')));
    final image = await boundary.toImage(pixelRatio: 1.5);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

void main() {
  late Directory tmp;
  late _Share share;
  late _Client client;
  final office = WgKeys.generate().publicKey;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
  });

  /// A connected VPN shared with two devices, and one share joined before.
  Future<void> setUpShare(WidgetTester tester, {_Host? host}) async {
    await tester.runAsync(() async {
      await _loadFonts();
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('irnet_share_ui');
      client = _Client();
      late V2rayBloc v;
      share = _Share(
        store: V2rayStore(),
        host: host ?? _Host(),
        vpnConnected: () => v.value.connection.isConnected,
        links: _NoLinks(),
        finder: _Finder([
          FoundShare(
              address: InternetAddress('192.168.1.20'), hostId: office, name: 'Office laptop', port: 51820, pairing: true),
        ]),
        pairingClient: client,
      );
      v = V2rayBloc(engine: FakeEngine(tmp), share: share);
      bloc.v2ray = v;
      await v.initialize();
      await v.importText('trojan://pw@de.example.com:443#%F0%9F%87%A9%F0%9F%87%AA%20Germany');
      await v.importText(ShareConfig.clientLink(
        privateKey: WgKeys.generate().privateKey,
        hostId: WgKeys.generate().publicKey,
        hostName: 'Home PC',
        address: '10.250.77.4',
        endpointHost: '192.168.1.30',
        port: 51820,
        hotspot: false,
      ));
      await v.connect(v.value.profiles.first.id);
      await share.setEnabled(true);
      await share.makeQr(deviceName: 'iPad', endpoint: _hotspot);
      await share.makeQr(deviceName: 'Kids tablet', endpoint: _hotspot);
    });
  }

  Future<void> tearDownShare(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await bloc.v2ray.dispose();
      await tmp.delete(recursive: true);
    });
  }

  Future<void> pumpPage(WidgetTester tester, Size size, {required bool compact}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: VpnSection(compact: compact)),
        ),
      ),
    ));
    await tester.pump();
    await tester.tap(find.text('Share'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// Lets real I/O (sockets, the fake core) go on, and draws, until [done];
  /// then lets animations (a dialog fading in) finish.
  Future<void> settle(WidgetTester tester, [bool Function()? done]) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
      if (i >= 2 && (done == null || done())) break;
    }
    await tester.pump(const Duration(milliseconds: 400));
  }

  Finder inDialog(String text) => find.descendant(of: find.byType(AlertDialog), matching: find.text(text));

  testWidgets('phone: sharing, what shared devices get with the VPN off, adding a device', (tester) async {
    debugShareAsPhone = true;
    addTearDown(() => debugShareAsPhone = null);
    await setUpShare(tester);
    await pumpPage(tester, const Size(390, 1500), compact: true);

    expect(find.text('Sharing IRNet\'s VPN'), findsOneWidget);
    expect(find.text('2 devices can go online through it.'), findsOneWidget);
    expect(find.text('DEVICES · 2'), findsOneWidget);
    expect(find.text('Kids tablet'), findsOneWidget);
    expect(find.text('When a VPN is turned off here'), findsOneWidget);
    expect(find.text('Other devices cut off from the internet (kill-switch)'), findsOneWidget);
    expect(find.text('Other devices stay online as a regular hotspot'), findsOneWidget);
    expect(find.text('Scan QR code'), findsOneWidget);
    expect(find.text('Shared from Home PC'), findsOneWidget);
    expect(find.text('Not in use'), findsOneWidget);
    await _shot(tester, 'share_phone_on');

    await tester.tap(find.text('Good to know'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('Bypass LAN'), findsOneWidget);
    await _shot(tester, 'share_phone_tips');
    await tester.tap(find.text('Good to know'));
    await tester.pump();

    // The VPN goes off: sharing pauses, and says how to bring it back.
    await tester.runAsync(() => bloc.v2ray.disconnect());
    await settle(tester, () => !share.status.vpnOn);
    expect(find.text('Other devices are cut off from the internet'), findsOneWidget);
    expect(find.text('IRNet\'s VPN is off. Connect it to get them back online.'), findsOneWidget);
    expect(find.text('Connect the VPN'), findsOneWidget);
    await _shot(tester, 'share_phone_paused');

    await tester.tap(find.text('Other devices stay online as a regular hotspot'));
    await settle(tester, () => share.route == ShareRoute.device && !share.busy);
    expect(share.route, ShareRoute.device);
    expect(find.text('Other devices are online as a regular hotspot'), findsOneWidget);
    await _shot(tester, 'share_phone_own_internet');

    // Add a device: a QR code, the code to type, and the hotspot. Pairing
    // opens outside the test's fake clock, so its server can answer the
    // real client below; the dialog uses the open one.
    await tester.runAsync(share.openPairing);
    await tester.tap(find.text('Add a device'));
    await settle(tester, () => share.code != null);
    final code = share.code!;
    expect(find.byType(QrCodeView), findsOneWidget);
    expect(find.text('${code.substring(0, 3)} ${code.substring(3)}'), findsOneWidget);
    expect(find.text('Hotspot settings'), findsOneWidget);
    await _shot(tester, 'share_phone_add_device');

    // A laptop pairs with the code: the dialog says so, with a new code.
    await tester.runAsync(() => PairingClient(port: share.pairingPort!)
        .pair(InternetAddress.loopbackIPv4, code, name: 'Laptop', publicKey: WgKeys.generate().publicKey));
    await settle(tester, () => share.lastPaired != null);
    expect(find.textContaining('Laptop was added'), findsOneWidget);
    expect(share.code, isNot(code));
    await _shot(tester, 'share_phone_add_device_paired');
    await tester.tap(inDialog('Done'));
    await settle(tester);
    expect(find.text('DEVICES · 3'), findsOneWidget);

    await tearDownShare(tester);
  });

  testWidgets('phone: joining by code connects, and a scanned QR code pairs at once', (tester) async {
    debugShareAsPhone = true;
    addTearDown(() => debugShareAsPhone = null);
    await setUpShare(tester);
    await tester.runAsync(() => bloc.v2ray.disconnect());
    await pumpPage(tester, const Size(390, 1500), compact: true);

    await tester.tap(find.text('Enter code'));
    await settle(tester);
    expect(inDialog('Scan QR code'), findsOneWidget);
    await _shot(tester, 'share_phone_join');

    await tester.enterText(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)), '482913');
    await tester.pump();
    await tester.tap(inDialog('Connect'));
    await settle(tester, () => client.pending.isNotEmpty);
    expect(inDialog('Pairing…'), findsOneWidget);
    await _shot(tester, 'share_phone_join_pairing');

    client.pending.removeAt(0).complete(
        PairingGrant(hostId: office, hostName: 'Office laptop', address: '10.250.77.3', port: 51820));
    await settle(tester, () => bloc.v2ray.value.connection.isConnected);
    expect(find.textContaining('“Shared from Office laptop” is added'), findsOneWidget);
    expect(find.text('Connected. This phone now goes online through it.'), findsOneWidget);
    expect(bloc.v2ray.value.connection.profileName, 'Shared from Office laptop');
    await _shot(tester, 'share_phone_join_connected');
    await tester.tap(inDialog('Done'));
    await settle(tester);
    expect(find.text('Connected'), findsWidgets);
    expect(find.text('Disconnect'), findsWidgets);
    await _shot(tester, 'share_phone_joined');

    // A QR code: pairing starts at once, with the device's name.
    final context = tester.element(find.byType(VpnSection));
    unawaited(showJoinShareDialog(context,
        invite: ShareInvite(
            code: '730114', hostId: WgKeys.generate().publicKey, hostName: 'Sara’s phone', addresses: ['192.168.43.1'])));
    await settle(tester, () => client.pending.isNotEmpty);
    expect(inDialog('Pairing with Sara’s phone…'), findsOneWidget);
    await _shot(tester, 'share_phone_join_qr');
    client.pending.removeAt(0).completeError(const PairingException(
        'Couldn\'t reach 192.168.43.1. Check that both devices are on the same hotspot or Wi-Fi and that the code '
        'is still showing.',
        unreachable: true));
    await settle(tester);
    expect(find.textContaining('Couldn\'t reach 192.168.43.1'), findsOneWidget);
    await _shot(tester, 'share_phone_join_qr_failed');
    await tester.tap(inDialog('Cancel'));
    await settle(tester);
    await tearDownShare(tester);
  });

  testWidgets('phone: IRNet\'s own hotspot in Add a device, and joining one from a QR code', (tester) async {
    debugShareAsPhone = true;
    addTearDown(() => debugShareAsPhone = null);
    final host = _PhoneHost();
    await setUpShare(tester, host: host);
    await pumpPage(tester, const Size(390, 1500), compact: true);
    await tester.tap(find.text('Good to know'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('IRNet runs a hotspot of its own'), findsOneWidget);
    await tester.tap(find.text('Good to know'));
    await tester.pump();

    // On: its name and password, and the QR code carries them.
    await tester.runAsync(share.openPairing);
    await tester.tap(find.text('Add a device'));
    await settle(tester, () => share.code != null);
    expect(inDialog('This phone\'s hotspot is on'), findsOneWidget);
    expect(find.textContaining('IRNet turned on “AndroidShare_5521”'), findsOneWidget);
    expect(find.text('Password: q7w8e9r0t1'), findsOneWidget);
    expect(find.text('Hotspot settings'), findsNothing);
    final invite = ShareInvite.parse(tester.widget<QrCodeView>(find.byType(QrCodeView)).data)!;
    expect(invite.wifi, _ownWifi);
    await _shot(tester, 'share_phone_add_device_hotspot');

    // Starting.
    host.report(const ShareHotspotStatus(state: 'starting'));
    await settle(tester);
    expect(inDialog('Turning this phone\'s hotspot on…'), findsOneWidget);

    // Not allowed yet (Android 12 and older ask for location access).
    host
      ..access = const HotspotAccess(permission: 'notDetermined', needsLocation: true)
      ..report(const ShareHotspotStatus(state: 'failed', reason: 'permission'));
    await tester.pump();
    await tester.runAsync(() => share.ensureHotspot());
    await settle(tester);
    expect(inDialog('Let IRNet turn on a hotspot'), findsOneWidget);
    expect(find.textContaining('IRNet never reads where you are'), findsOneWidget);
    await _shot(tester, 'share_phone_add_device_hotspot_allow');

    // Location off.
    host
      ..access = const HotspotAccess(permission: 'granted', needsLocation: true, locationOn: false)
      ..report(const ShareHotspotStatus(state: 'failed', reason: 'location'));
    await settle(tester);
    expect(inDialog('Turn on Location'), findsOneWidget);
    expect(inDialog('Location settings'), findsOneWidget);
    await _shot(tester, 'share_phone_add_device_hotspot_location');

    // The phone's own hotspot is on: that one, by hand.
    host.report(const ShareHotspotStatus(state: 'failed', reason: 'busy'));
    await settle(tester);
    expect(find.textContaining('This phone\'s own hotspot is on'), findsOneWidget);
    expect(inDialog('Hotspot settings'), findsOneWidget);

    // Allowed: on.
    host
      ..access = const HotspotAccess(permission: 'notDetermined')
      ..onRequest = const HotspotAccess(permission: 'granted')
      ..report(const ShareHotspotStatus(state: 'failed', reason: 'permission'));
    await tester.pump();
    await tester.runAsync(() => share.ensureHotspot());
    await settle(tester);
    expect(find.textContaining('Nearby devices'), findsOneWidget);
    host.hotspot = const ShareHotspotStatus(state: 'on', wifi: _ownWifi);
    await tester.tap(inDialog('Allow'));
    await settle(tester, () => share.hotspot.on);
    expect(inDialog('This phone\'s hotspot is on'), findsOneWidget);

    // A device without IRNet: the hotspot's own Wi-Fi QR code.
    await tester.tap(inDialog('No IRNet on it?'));
    await settle(tester);
    expect(find.text('This phone\'s hotspot'), findsOneWidget);
    expect(find.text('Its camera joins it from this code.'), findsOneWidget);
    expect(tester.widgetList<QrCodeView>(find.byType(QrCodeView)).map((q) => q.data),
        contains('WIFI:T:WPA;S:AndroidShare_5521;P:q7w8e9r0t1;;'));
    await _shot(tester, 'share_phone_no_irnet_hotspot');
    await tester.tap(find.descendant(of: find.byType(AlertDialog).last, matching: find.text('Cancel')));
    await settle(tester);
    await tester.tap(inDialog('Done'));
    await settle(tester);
    await tester.runAsync(share.closePairing);

    // Scanning another phone's QR code: its hotspot is joined first.
    await tester.runAsync(() => bloc.v2ray.disconnect());
    final sara = WgKeys.generate().publicKey;
    final context = tester.element(find.byType(VpnSection));
    unawaited(showJoinShareDialog(context,
        invite: ShareInvite(
            code: '730114',
            hostId: sara,
            hostName: 'Sara’s phone',
            addresses: ['192.168.43.1'],
            wifi: const ShareWifi(ssid: 'AndroidShare_7710', pass: 'z9y8x7w6v5'))));
    await settle(tester, () => host.joins.isNotEmpty);
    expect(inDialog('Joining “AndroidShare_7710”…'), findsOneWidget);
    expect(find.text('The sharing device\'s hotspot. Tap Connect if Android asks.'), findsOneWidget);
    await _shot(tester, 'share_phone_join_hotspot');
    host.joins.single.complete(const WifiJoin(joined: true, addresses: ['192.168.43.20/24'], gateway: '192.168.43.1'));
    await settle(tester, () => client.pending.isNotEmpty);
    expect(inDialog('Pairing with Sara’s phone…'), findsOneWidget);
    client.pending.removeAt(0).complete(
        PairingGrant(hostId: sara, hostName: 'Sara’s phone', address: '10.250.77.5', port: 51820));
    await settle(tester, () => bloc.v2ray.value.connection.isConnected && host.releases.isNotEmpty);
    expect(find.textContaining('“Shared from Sara’s phone” is added'), findsOneWidget);
    expect(host.releases, [false], reason: 'the VPN holds the hotspot now');
    final used = bloc.v2ray.value.profiles.firstWhere((p) => p.share?.hostId == sara);
    expect(used.share?.wifi, const ShareWifi(ssid: 'AndroidShare_7710', pass: 'z9y8x7w6v5'));
    await tester.tap(inDialog('Done'));
    await settle(tester);
    await tearDownShare(tester);
  });

  testWidgets('phone: a hotspot Android turned off is said on the Share tab, and turned on again from there',
      (tester) async {
    debugShareAsPhone = true;
    addTearDown(() => debugShareAsPhone = null);
    final host = _PhoneHost();
    await setUpShare(tester, host: host);
    await pumpPage(tester, const Size(390, 1500), compact: true);
    expect(find.text('This phone\'s hotspot turned off'), findsNothing);

    // Android ends one no device uses; sharing itself goes on.
    host.report(const ShareHotspotStatus(state: 'off', reason: 'stopped'));
    await settle(tester);
    expect(find.text('This phone\'s hotspot turned off'), findsOneWidget);
    expect(find.text('Sharing IRNet\'s VPN'), findsOneWidget);
    await _shot(tester, 'share_phone_hotspot_off');

    // Its button opens Add a device, which turns it on and shows its code.
    host.hotspot = const ShareHotspotStatus(state: 'on', wifi: _ownWifi);
    await tester.tap(find.text('Turn it on'));
    await settle(tester, () => share.code != null && share.hotspot.on);
    expect(inDialog('This phone\'s hotspot is on'), findsOneWidget);
    expect(find.text('This phone\'s hotspot turned off'), findsNothing);

    // A code runs out after a while; the window says so and makes another.
    final code = share.code;
    await tester.runAsync(share.closePairing);
    await settle(tester);
    expect(find.text('The code ran out: each one works for 10 minutes.'), findsOneWidget);
    expect(find.textContaining('The code works while'), findsNothing);
    expect(find.byType(QrCodeView), findsNothing);
    await _shot(tester, 'share_phone_code_ran_out');
    await tester.tap(inDialog('Show a new code'));
    await settle(tester, () => share.code != null);
    expect(share.code, isNot(code));
    expect(find.byType(QrCodeView), findsOneWidget);

    // Off because sharing is off, or not allowed: not this.
    host.report(const ShareHotspotStatus(state: 'failed', reason: 'busy'));
    await tester.pump();
    expect(share.hotspotWentOff, isFalse);
  });

  testWidgets('desktop: sharing this computer\'s VPN', (tester) async {
    debugShareAsPhone = false;
    addTearDown(() => debugShareAsPhone = null);
    await setUpShare(tester);
    await pumpPage(tester, const Size(760, 1300), compact: false);
    expect(find.textContaining('through this computer\'s VPN'), findsOneWidget);
    expect(find.text('Scan QR code'), findsNothing);
    expect(find.text('Enter code'), findsOneWidget);
    await _shot(tester, 'share_desktop_on');

    await tester.tap(find.text('Enter code'));
    await settle(tester);
    expect(inDialog('Scan QR code'), findsNothing);
    await _shot(tester, 'share_desktop_join');
    await tester.tap(inDialog('Cancel'));
    await settle(tester);
    await tearDownShare(tester);
  });
}
