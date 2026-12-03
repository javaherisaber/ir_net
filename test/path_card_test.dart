// The "Where it breaks" card in its main states. With IRNET_SCREENSHOTS set
// to a folder, each state is also saved there as a PNG.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/ui/path_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/utils/physical_link.dart';

/// Serves one fixed path state.
class _FixedPath extends QualityBloc {
  _FixedPath(this.state);
  final PathState state;

  @override
  Stream<PathState> get pathState => Stream.value(state);
}

Future<void> _loadFonts() async {
  Future<ByteData> file(String path) async => ByteData.sublistView(await File(path).readAsBytes());
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
  await (FontLoader(AppFonts.ui)..addFont(file('assets/fonts/SpaceGrotesk.ttf'))).load();
  await (FontLoader(AppFonts.mono)..addFont(file('assets/fonts/JetBrainsMono.ttf'))).load();
  final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (icons.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(file(icons.path))).load();
  }
}

final _link = PhysicalLink(
  interface: 'en0',
  index: 15,
  address: InternetAddress('192.168.10.29'),
  gateway: InternetAddress('192.168.11.1'),
  kind: LinkKind.wifi,
  label: 'Wi-Fi',
  tunnelInPath: true,
  tunnelName: 'utun4',
  vpnService: 'V2Box',
);

const _router = HopReport(HopHealth.ok, rtt: 4.6, loss: 0, jitter: 1.2, sent: 30, received: 30);
const _line = HopReport(HopHealth.ok, rtt: 84, loss: 0, jitter: 3, sent: 36, received: 36);
const _iran = HopReport(HopHealth.ok, rtt: 11, sent: 2, received: 2);
const _down = HopReport(HopHealth.down, sent: 12, received: 0);

PathState _state({
  HopReport router = _router,
  HopReport line = _line,
  HopReport iran = _iran,
  HopReport? vpn = const HopReport(HopHealth.ok, rtt: 141, loss: 0.5, jitter: 6, sent: 60, received: 59),
  bool viaVpn = true,
  PhysicalLink? link,
  bool measuring = false,
}) =>
    PathState(
      supported: true,
      running: true,
      linkKnown: !measuring,
      link: link ?? _link,
      viaVpn: viaVpn,
      vpnName: viaVpn ? 'V2Box' : null,
      tunnelName: viaVpn ? 'utun4' : null,
      check: measuring
          ? null
          : checkPath(
              hasLink: true,
              router: router,
              abroad: line,
              iran: iran,
              vpn: viaVpn ? vpn : null,
              routerAddress: '192.168.11.1',
              vpnName: viaVpn ? 'V2Box' : null,
            ),
    );

void main() {
  setUpAll(() async {
    // The global AppBloc creates a system-tray window handle on construction.
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
    await _loadFonts();
  });

  Future<void> show(WidgetTester tester, PathState state, String name, {double width = 900}) async {
    bloc.quality = _FixedPath(state);
    tester.view.physicalSize = Size(width, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(),
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: RepaintBoundary(key: const ValueKey('card'), child: PathCheckCard(compact: width < 600)),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();
    final dir = Platform.environment['IRNET_SCREENSHOTS'];
    if (dir == null) return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('card')));
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(dir).create(recursive: true);
      await File('$dir/path_$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    });
  }

  testWidgets('the VPN is down, the line works: the VPN tile is blamed', (tester) async {
    await show(tester, _state(vpn: _down), 'vpn_down');
    expect(find.text('WHERE IT BREAKS'), findsOneWidget);
    expect(find.text('The VPN isn\'t working'), findsOneWidget);
    expect(find.textContaining('nothing gets through V2Box'), findsOneWidget);
    expect(find.text('LINE, AROUND THE VPN'), findsOneWidget);
    expect(find.text('84 ms'), findsOneWidget);
    expect(find.text('Iran 11 ms'), findsOneWidget);
    expect(find.text('Down'), findsOneWidget);
    expect(find.text('Wi-Fi (en0) · 192.168.11.1'), findsOneWidget);
    expect(find.text('V2Box · utun4'), findsOneWidget);
    expect(find.text('LIVE'), findsOneWidget);
  });

  testWidgets('the line is down: says it isn\'t the VPN', (tester) async {
    await show(tester, _state(line: _down, iran: _down, vpn: _down), 'line_down');
    expect(find.text('The internet line is down'), findsOneWidget);
    expect(find.textContaining('not the VPN'), findsOneWidget);
    expect(find.text('Iran: no answer'), findsOneWidget);
  });

  testWidgets('international access is cut', (tester) async {
    await show(tester, _state(line: _down, vpn: _down), 'international');
    expect(find.text('International internet is cut'), findsOneWidget);
  });

  testWidgets('weak VPN on a clean line', (tester) async {
    await show(
        tester,
        _state(vpn: const HopReport(HopHealth.weak, rtt: 310, loss: 7.5, jitter: 64, sent: 60, received: 55)),
        'vpn_weak');
    expect(find.text('The VPN is the weak part'), findsOneWidget);
    expect(find.text('7.5% loss · 64 ms jitter'), findsOneWidget);
  });

  testWidgets('jitter on the way to the router: the Wi-Fi is blamed, not the VPN', (tester) async {
    await show(
        tester,
        _state(
          router: const HopReport(HopHealth.weak, rtt: 27, loss: 0, jitter: 38, sent: 30, received: 30),
          line: const HopReport(HopHealth.weak, rtt: 132, loss: 0, jitter: 52, sent: 36, received: 36),
          vpn: const HopReport(HopHealth.weak, rtt: 164, loss: 0, jitter: 73, sent: 60, received: 60),
        ),
        'wifi_weak');
    expect(find.text('Wi-Fi or local network is unstable'), findsOneWidget);
    expect(find.textContaining('much of what the line shows'), findsOneWidget);
  });

  testWidgets('a VPN that adds little: the line under it is blamed', (tester) async {
    await show(
        tester,
        _state(
          line: const HopReport(HopHealth.ok, rtt: 126, loss: 0, jitter: 48, sent: 36, received: 36),
          vpn: const HopReport(HopHealth.weak, rtt: 157, loss: 0, jitter: 66, sent: 60, received: 60),
        ),
        'vpn_adds_little');
    expect(find.text('The line itself is weak'), findsOneWidget);
    expect(find.textContaining('the VPN adds only 31 ms'), findsOneWidget);
  });

  testWidgets('a router slow to answer pings on a fine line: all fine', (tester) async {
    await show(
        tester,
        _state(router: const HopReport(HopHealth.weak, rtt: 34, loss: 0, jitter: 43, sent: 18, received: 18)),
        'router_slow_pings');
    expect(find.text('Router, line and VPN look fine'), findsOneWidget);
    expect(find.textContaining('Poor at answering pings'), findsOneWidget);
  });

  testWidgets('all fine without a VPN; a system proxy is pointed out', (tester) async {
    final link = PhysicalLink(
      interface: 'en0',
      address: InternetAddress('192.168.10.29'),
      gateway: InternetAddress('192.168.11.1'),
      kind: LinkKind.wifi,
      label: 'Wi-Fi',
      systemProxy: '127.0.0.1:1087',
    );
    await show(tester, _state(viaVpn: false, link: link), 'fine_proxy');
    expect(find.text('Router and line look fine'), findsOneWidget);
    expect(find.text('LINE'), findsOneWidget);
    expect(find.text('No VPN'), findsOneWidget);
    expect(find.textContaining('A system proxy is set (127.0.0.1:1087)'), findsOneWidget);
  });

  testWidgets('measuring, and a narrow window stacks the hops', (tester) async {
    await show(tester, _state(measuring: true), 'measuring');
    expect(find.text('Measuring…'), findsWidgets);
    await show(tester, _state(vpn: _down), 'vpn_down_narrow', width: 400);
    final router = tester.getRect(find.text('ROUTER'));
    final vpn = tester.getRect(find.text('VPN'));
    expect(vpn.top, greaterThan(router.bottom), reason: 'one under the other');
  });
}
