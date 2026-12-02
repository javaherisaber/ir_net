// The Contact section: each row opens its link (mailto, Telegram, GitHub),
// copies its value, and falls back to copying when nothing can open it.
// Fails on any layout overflow, from phone to desktop widths.
//
// Set IRNET_SCREENSHOTS=/some/dir to also save PNGs:
//   IRNET_SCREENSHOTS=/tmp/shots flutter test test/contact_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/ui/contact_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/utils/app_info.dart';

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

  Future<void> shot(WidgetTester tester, String name) async {
    final dir = Platform.environment['IRNET_SCREENSHOTS'];
    if (dir == null) return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('shot')));
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(dir).create(recursive: true);
      await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
    });
  }

  late List<Uri> opened;
  late bool canOpen;
  late List<String> copied;

  setUp(() {
    opened = [];
    canOpen = true;
    copied = [];
    ContactSection.opener = (uri) async {
      opened.add(uri);
      return canOpen;
    };
    AppInfo.version = '2.0.0';
  });

  tearDown(() {
    ContactSection.opener = openExternally;
    AppInfo.version = '';
  });

  Future<void> pump(WidgetTester tester, Size size, {required bool compact}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: SingleChildScrollView(
            padding: compact ? const EdgeInsets.fromLTRB(16, 8, 16, 24) : const EdgeInsets.all(20),
            child: ContactSection(compact: compact),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  /// Taps, then lets the snack bar (if any) slide in.
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('every row opens its link: mailto, Telegram and GitHub', (tester) async {
    await tester.runAsync(loadFonts);
    await pump(tester, const Size(760, 620), compact: false);
    await shot(tester, 'contact_desktop');

    expect(find.text('CONTACT THE DEVELOPER'), findsOneWidget);
    expect(find.text('SOURCE CODE'), findsOneWidget);
    expect(find.text('v2.0.0'), findsOneWidget, reason: 'the version, for bug reports');

    await tap(tester, find.text('m.javaherisaber@gmail.com'));
    final mail = opened.single;
    expect(mail.scheme, 'mailto');
    expect(mail.path, 'm.javaherisaber@gmail.com');
    expect(mail.toString(), 'mailto:m.javaherisaber@gmail.com?subject=IRNet%202.0.0',
        reason: 'a space, not "+", in the subject');

    // The whole row is the target, not just its text.
    await tap(tester, find.text('Telegram'));
    expect(opened.last, Uri.parse('https://t.me/mehdi_javaherisaber'));
    await tap(tester, find.byIcon(Icons.code));
    expect(opened.last, Uri.parse('https://github.com/javaherisaber/ir_net'));
    expect(opened, hasLength(3));
    expect(copied, isEmpty, reason: 'opened, so nothing copied');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('copy buttons copy the address or the full link', (tester) async {
    await tester.runAsync(loadFonts);
    await pump(tester, const Size(760, 620), compact: false);

    await tap(tester, find.byTooltip('Copy address'));
    expect(copied, ['m.javaherisaber@gmail.com']);
    expect(find.textContaining('Copied m.javaherisaber@gmail.com', findRichText: true), findsOneWidget);

    final links = find.byTooltip('Copy link');
    expect(links, findsNWidgets(2));
    await tap(tester, links.first);
    await tap(tester, links.last);
    expect(copied.skip(1), ['https://t.me/mehdi_javaherisaber', 'https://github.com/javaherisaber/ir_net']);
    expect(opened, isEmpty, reason: 'copying does not also open the link');
  });

  testWidgets('when no app can open a link, it is copied instead and says so', (tester) async {
    await tester.runAsync(loadFonts);
    canOpen = false;
    await pump(tester, const Size(390, 700), compact: true);

    await tap(tester, find.text('@mehdi_javaherisaber'));
    expect(opened.single, Uri.parse('https://t.me/mehdi_javaherisaber'));
    expect(copied, ['https://t.me/mehdi_javaherisaber']);
    expect(
        find.textContaining('No app could open Telegram, so it was copied: https://t.me/mehdi_javaherisaber',
            findRichText: true),
        findsOneWidget);
    await shot(tester, 'contact_phone_fallback');

    await tap(tester, find.text('Email'));
    expect(copied.last, 'm.javaherisaber@gmail.com');
    expect(find.textContaining('No app could open Email', findRichText: true), findsOneWidget);
  });

  testWidgets('fits from a small phone to a wide desktop window', (tester) async {
    await tester.runAsync(loadFonts);
    for (final (size, compact) in [
      (const Size(320, 640), true),
      (const Size(360, 640), true),
      (const Size(430, 900), true),
      (const Size(560, 700), false),
      (const Size(1400, 800), false),
    ]) {
      await pump(tester, size, compact: compact);
      expect(tester.takeException(), isNull, reason: '$size');
      // The whole address stays readable: scaled down a little, not cut short.
      final address = tester.getRect(find.text('m.javaherisaber@gmail.com'));
      expect(address.right, lessThanOrEqualTo(tester.getRect(find.byTooltip('Copy address')).left), reason: '$size');
      expect(find.byIcon(Icons.open_in_new), compact ? findsNothing : findsNWidgets(3), reason: '$size');
    }
    await shot(tester, 'contact_wide');
  });

  testWidgets("Home's Contact card names what it opens", (tester) async {
    await tester.runAsync(loadFonts);
    var taps = 0;
    tester.view.physicalSize = const Size(360, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: ContactSummaryCard(onTap: () => taps++),
        ),
      ),
    ));
    expect(find.text('Contact & source code'), findsOneWidget);
    expect(find.text('Email, Telegram and GitHub'), findsOneWidget);
    await tester.tap(find.byType(ContactSummaryCard));
    expect(taps, 1);
  });
}
