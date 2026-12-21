import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/ui/update_banner.dart';
import 'package:ir_net/utils/update_checker.dart';

void main() {
  Future<void> loadFonts() async {
    Future<ByteData> file(String path) async => ByteData.sublistView(await File(path).readAsBytes());
    await (FontLoader(AppFonts.ui)..addFont(file('assets/fonts/SpaceGrotesk.ttf'))).load();
    final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
        File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
    final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(file(icons.path))).load();
  }

  const info = UpdateInfo(version: '1.7.0', url: 'https://github.com/javaherisaber/ir_net/releases/tag/1.7.0');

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

  testWidgets('the banner names the release, opens it, and hides on ×', (tester) async {
    await tester.runAsync(loadFonts);
    var opened = 0, dismissed = 0;
    Future<void> pump(double width, {required bool compact}) async {
      tester.view.physicalSize = Size(width, 200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(RepaintBoundary(
        key: const ValueKey('shot'),
        child: MaterialApp(
          theme: buildAppTheme(),
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            backgroundColor: AppColors.panel,
            body: Padding(
              padding: const EdgeInsets.all(12),
              child: Align(
                alignment: Alignment.topCenter,
                child: UpdateBanner(
                  compact: compact,
                  testInfo: info,
                  onOpen: () => opened++,
                  onDismiss: () => dismissed++,
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    // The desktop sidebar is 240 px wide with 12 px padding.
    await pump(240, compact: false);
    expect(find.text('Update available'), findsOneWidget);
    expect(find.text('IRNet 1.7.0 is out.'), findsOneWidget);
    await shot(tester, 'update_sidebar');

    await tester.tap(find.text('Download on GitHub'));
    expect(opened, 1);
    await tester.tap(find.byIcon(Icons.close));
    expect(dismissed, 1);
    expect(opened, 1, reason: '× doesn\'t open the page');

    await pump(375, compact: true);
    await shot(tester, 'update_phone');
  });

  group('where IRNet can install the release itself', () {
    late int opened, installs, cancels;

    Future<void> pump(WidgetTester tester, UpdateInstallState state, {double width = 240}) async {
      tester.view.physicalSize = Size(width, 220);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(RepaintBoundary(
        key: const ValueKey('shot'),
        child: MaterialApp(
          theme: buildAppTheme(),
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            backgroundColor: AppColors.panel,
            body: Padding(
              padding: const EdgeInsets.all(12),
              child: Align(
                alignment: Alignment.topCenter,
                child: UpdateBanner(
                  testInfo: info,
                  testCanInstall: true,
                  testInstall: state,
                  onOpen: () => opened++,
                  onDismiss: () {},
                  onInstall: () => installs++,
                  onCancel: () => cancels++,
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    setUp(() => opened = installs = cancels = 0);

    testWidgets('"Install update" installs; the release page stays a link', (tester) async {
      await tester.runAsync(loadFonts);
      await pump(tester, UpdateInstallState.idle);
      await shot(tester, 'update_install');
      expect(find.text('Download on GitHub'), findsNothing);
      await tester.tap(find.text('Update available'));
      expect(opened, 0, reason: 'the banner itself no longer opens the page');
      await tester.tap(find.text('Install update'));
      expect(installs, 1);
      await tester.tap(find.text('Release page'));
      expect(opened, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a download shows its progress and can be cancelled', (tester) async {
      await tester.runAsync(loadFonts);
      await pump(tester, const UpdateInstallState(UpdateStage.downloading, received: 45, total: 100));
      await shot(tester, 'update_downloading');
      expect(find.text('Downloading 45%'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.45);
      expect(find.byIcon(Icons.close), findsNothing, reason: 'no hiding mid-download');
      await tester.tap(find.text('Cancel'));
      expect(cancels, 1);

      await pump(tester, const UpdateInstallState(UpdateStage.downloading, received: 3 * 1024 * 1024));
      expect(find.text('Downloading 3.0 MB'), findsOneWidget, reason: 'size unknown');
    });

    testWidgets('a failed download says so and offers another try', (tester) async {
      await tester.runAsync(loadFonts);
      await pump(tester, const UpdateInstallState(UpdateStage.failed, message: 'Download failed.'));
      await shot(tester, 'update_failed');
      expect(find.text('Download failed.'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(installs, 1);
      expect(find.text('Release page'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('once the installer is open it can be opened again', (tester) async {
      await pump(tester, const UpdateInstallState(UpdateStage.done, message: 'Installer opened.'));
      expect(find.text('Installer opened.'), findsOneWidget);
      expect(find.text('Install update'), findsNothing);
      await tester.tap(find.text('Open again'));
      expect(installs, 1, reason: 'a closed installer can be started again');
      await tester.tap(find.text('Release page'));
      expect(opened, 1);

      await pump(tester, const UpdateInstallState(UpdateStage.installing, message: 'Closing IRNet to update…'));
      expect(find.text('Closing IRNet to update…'), findsOneWidget);
    });
  });
}
