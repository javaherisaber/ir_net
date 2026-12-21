import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/shield/shield_monitor.dart';
import 'package:ir_net/ui/connection_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/utils/cmd.dart';
import 'package:ir_net/utils/system_shortcuts.dart';

void main() {
  Future<void> loadFonts() async {
    Future<ByteData> file(String path) async => ByteData.sublistView(await File(path).readAsBytes());
    await (FontLoader(AppFonts.ui)..addFont(file('assets/fonts/SpaceGrotesk.ttf'))).load();
    await (FontLoader(AppFonts.mono)..addFont(file('assets/fonts/JetBrainsMono.ttf'))).load();
    final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
        File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
    final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(file(icons.path))).load();
  }

  const lookup = {
    'query': '45.76.91.5',
    'country': 'Germany',
    'countryCode': 'DE',
    'regionName': 'Hesse',
    'city': 'Frankfurt am Main',
    'isp': 'The Constant Company',
  };
  final network = LocalNetworksResult(
    [NetworkInterface('Wi-Fi (en0)', '192.168.70.133'), NetworkInterface('VPN tunnel (utun4)', '240.0.0.2')],
    ['1.1.1.1', '1.0.0.1'],
  );

  Future<void> pump(WidgetTester tester, Size size, {required bool compact, SystemShortcuts? shortcuts}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: ConnectionDetails(
              compact: compact,
              testLookup: lookup,
              testNetwork: network,
              testShortcuts: shortcuts ?? SystemShortcuts(const []),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  Future<void> shot(WidgetTester tester, String name) async {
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

  String? copied;
  void mockClipboard(WidgetTester tester) {
    copied = null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  }

  testWidgets('details read clearly, and a local IP copies on click', (tester) async {
    await tester.runAsync(loadFonts);
    mockClipboard(tester);

    await pump(tester, const Size(780, 640), compact: false);
    expect(find.text('Germany'), findsWidgets);
    expect(find.text('45.76.91.5'), findsOneWidget);
    expect(find.text('Primary'), findsOneWidget);
    expect(find.text('Wi-Fi'), findsOneWidget);
    expect(find.text('en0'), findsOneWidget);
    await shot(tester, 'connection_desktop');

    await tester.tap(find.text('192.168.70.133'));
    await tester.pump();
    expect(copied, '192.168.70.133');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Copied', findRichText: true), findsOneWidget);

    await tester.tap(find.text('45.76.91.5'));
    await tester.pump();
    expect(copied, '45.76.91.5');

    await pump(tester, const Size(390, 1100), compact: true);
    await tester.tap(find.text('1.0.0.1'));
    await tester.pump();
    expect(copied, '1.0.0.1');
    await tester.pump(const Duration(seconds: 3));
    await shot(tester, 'connection_phone');
  });

  testWidgets('every location value copies on click, and Copy all copies them as lines', (tester) async {
    mockClipboard(tester);
    await pump(tester, const Size(780, 640), compact: false);

    for (final (finder, value) in [
      (find.text('Germany').last, 'Germany'),
      (find.text('Hesse'), 'Hesse'),
      (find.text('Frankfurt am Main'), 'Frankfurt am Main'),
      (find.text('The Constant Company').last, 'The Constant Company'),
      // The "You appear in" card's place and ISP lines.
      (find.text('Frankfurt am Main, Hesse'), 'Frankfurt am Main, Hesse'),
      (find.text('The Constant Company').first, 'The Constant Company'),
    ]) {
      copied = null;
      await tester.tap(finder);
      await tester.pump();
      expect(copied, value);
    }

    await tester.tap(find.text('Copy all'));
    await tester.pump();
    expect(
        copied,
        'Public IP: 45.76.91.5\n'
        'Country: Germany (DE)\n'
        'Region: Hesse\n'
        'City: Frankfurt am Main\n'
        'Network: The Constant Company\n'
        'DNS: 1.1.1.1, 1.0.0.1\n'
        'Local IP: Wi-Fi (en0) 192.168.70.133\n'
        'Local IP: VPN tunnel (utun4) 240.0.0.2');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Copied connection details', findRichText: true), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));

    // Phone layout has Copy all too.
    await pump(tester, const Size(390, 1100), compact: true);
    copied = null;
    await tester.tap(find.text('Copy all'));
    await tester.pump();
    expect(copied, startsWith('Public IP: 45.76.91.5\n'));
    await tester.pump(const Duration(seconds: 3));
  });

  test('connectionSummary leaves out what is unknown', () {
    expect(connectionSummary(const ConnectionInfo(), null), '');
    expect(connectionSummary(const ConnectionInfo(ip: '1.2.3.4', country: 'Iran'), null),
        'Public IP: 1.2.3.4\nCountry: Iran');
  });

  testWidgets('unknown values have nothing to copy', (tester) async {
    mockClipboard(tester);
    tester.view.physicalSize = const Size(780, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ConnectionDetails(testLookup: const {'query': '5.6.7.8'}, testNetwork: LocalNetworksResult([], [])),
        ),
      ),
    ));
    await tester.pump();
    await tester.tap(find.text('—').first);
    await tester.pump();
    expect(copied, isNull, reason: 'a dash is never copied');
    expect(find.byTooltip('Copy 5.6.7.8'), findsOneWidget);
    expect(find.byTooltip('Copy —'), findsNothing);
  });

  group('"Connected from" tile', () {
    late ShieldMonitor shield;
    setUp(() => shield = ShieldMonitor(route: () => null, routeChanges: () => const Stream.empty()));
    tearDown(() => shield.dispose());

    for (final compact in [false, true]) {
      testWidgets('its values copy on click, the rest opens the details (${compact ? 'phone' : 'desktop'})',
          (tester) async {
        mockClipboard(tester);
        var opened = 0;
        tester.view.physicalSize = compact ? const Size(390, 700) : const Size(1000, 400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(20),
              child: ConnectionHeroCard(
                compact: compact,
                onDetails: () => opened++,
                testLookup: lookup,
                testNetwork: network,
                testShield: shield,
              ),
            ),
          ),
        ));
        await tester.pump();

        final values = {
          '45.76.91.5': '45.76.91.5',
          '1.0.0.1': '1.0.0.1',
          'Germany': 'Germany',
          'Frankfurt am Main · Hesse': 'Frankfurt am Main · Hesse',
          'The Constant Company': 'The Constant Company',
        };
        for (final MapEntry(key: shown, value: value) in values.entries) {
          copied = null;
          await tester.tap(find.text(shown));
          await tester.pump();
          expect(copied, value, reason: shown);
        }
        expect(opened, 0, reason: 'copying does not open the details');
        await tester.pump(const Duration(seconds: 3));

        await tester.tap(find.text('CONNECTED FROM'));
        await tester.pump();
        expect(opened, 1);
      });
    }
  });

  testWidgets('system shortcuts open their screen, and say so when one fails', (tester) async {
    final started = <ShortcutCommand>[];
    final shortcuts = SystemShortcuts(resolveShortcuts(ShortcutOs.windows), launch: (c) async {
      if (c.args.contains('firewall.cpl')) throw const OSError('not found');
      started.add(c);
    });

    await pump(tester, const Size(780, 1000), compact: false, shortcuts: shortcuts);
    expect(find.text('System network settings'), findsOneWidget);
    expect(find.text('Network adapters'), findsOneWidget);
    expect(find.text('Resource monitor'), findsOneWidget);

    await tester.tap(find.text('Network adapters'));
    await tester.pump();
    expect(started, [const ShortcutCommand('control.exe', ['ncpa.cpl'])]);

    await tester.tap(find.text('Firewall'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Couldn\'t open Firewall'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));

    // No shortcuts (phones, the browser, a bare Linux): no card.
    await pump(tester, const Size(390, 1100), compact: true, shortcuts: SystemShortcuts(const []));
    expect(find.text('System network settings'), findsNothing);
  });
}
