import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/known_service.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/ui/leak_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/utils/service_checker.dart';

// Widget tests replace dart:io's HttpClient with one that answers 400, so
// the checker's own tests live in leak_check_test.dart.
void main() {
  group('leak list', () {
    Future<void> loadFonts() async {
      Future<ByteData> file(String path) async => ByteData.sublistView(await File(path).readAsBytes());
      await (FontLoader(AppFonts.ui)..addFont(file('assets/fonts/SpaceGrotesk.ttf'))).load();
      await (FontLoader(AppFonts.mono)..addFont(file('assets/fonts/JetBrainsMono.ttf'))).load();
      final flutterRoot = Platform.environment['FLUTTER_ROOT'] ??
          File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
      final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
      if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(file(icons.path))).load();
    }

    List<LeakItem> items() => [
          LeakItem('https://developer.android.com', status: LeakStatus.passed)..ms = 312,
          LeakItem('https://dl.google.com/dl/android/maven2/com/android/tools/build/gradle/4.1.3/gradle-4.1.3.pom',
              status: LeakStatus.failed)
            ..failure = LeakFailure.http(403, 'Forbidden'),
          LeakItem('https://pub.dev/api/archives/live_event-1.0.0.tar.gz', status: LeakStatus.failed)
            ..failure = LeakFailure.from(
                const SocketException('Connection reset by peer', osError: OSError('Connection reset by peer', 54))),
          LeakItem('https://example.com', status: LeakStatus.loading),
        ];

    Future<void> pump(WidgetTester tester, Size size, {required bool compact, List<LeakItem>? list}) async {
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
              padding: const EdgeInsets.all(16),
              child: LeakList(compact: compact, items: list ?? items()),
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

    testWidgets('each failure says why, with the technical message one tap away', (tester) async {
      await tester.runAsync(loadFonts);
      await pump(tester, const Size(760, 700), compact: false);
      expect(find.text('Answered in 312 ms'), findsOneWidget);
      expect(find.text('Blocked for your location (403)'), findsOneWidget);
      expect(find.text('Connection cut'), findsOneWidget);
      expect(find.text('HTTP 403 Forbidden'), findsNothing);

      await tester.tap(find.text('Details').first);
      await tester.pump();
      expect(find.text('HTTP 403 Forbidden'), findsOneWidget);
      expect(find.text('Hide details'), findsOneWidget);
      await shot(tester, 'leak_desktop');

      await pump(tester, const Size(375, 900), compact: true);
      expect(find.text('Reachable · 312 ms'), findsOneWidget);
      expect(find.text('Checking…'), findsOneWidget);
      await shot(tester, 'leak_phone');
    });

    testWidgets('open details stay open while the site is re-checked', (tester) async {
      LeakItem item(LeakStatus status) => LeakItem('https://pub.dev', status: status)
        ..failure = status == LeakStatus.failed ? LeakFailure.http(403, 'Forbidden') : null;
      await pump(tester, const Size(760, 400), compact: false, list: [item(LeakStatus.failed)]);
      await tester.tap(find.text('Details'));
      await tester.pump();
      expect(find.text('HTTP 403 Forbidden'), findsOneWidget);

      // Every 20 s the row shows "Checking…" (no reason) until the answer.
      await pump(tester, const Size(760, 400), compact: false, list: [item(LeakStatus.loading)]);
      expect(find.text('HTTP 403 Forbidden'), findsNothing);
      await pump(tester, const Size(760, 400), compact: false, list: [item(LeakStatus.failed)]);
      expect(find.text('HTTP 403 Forbidden'), findsOneWidget);
    });

    testWidgets('a removed row takes its open details with it; no rows left shows the empty text', (tester) async {
      LeakItem failed(String url) => LeakItem(url, status: LeakStatus.failed)..failure = LeakFailure.http(403, 'Forbidden');
      await pump(tester, const Size(760, 500), compact: false,
          list: [failed('https://a.example'), failed('https://b.example')]);
      await tester.tap(find.text('Details').first);
      await tester.pump();
      expect(find.text('HTTP 403 Forbidden'), findsOneWidget);

      await pump(tester, const Size(760, 500), compact: false, list: [failed('https://b.example')]);
      expect(find.text('HTTP 403 Forbidden'), findsNothing);
      expect(find.text('Details'), findsOneWidget);

      await pump(tester, const Size(760, 500), compact: false, list: []);
      expect(find.text('No sites monitored yet'), findsOneWidget);
      expect(find.text('https://b.example'), findsNothing);
    });

    List<ServiceStatus> services() {
      ProbeResult ok(ServiceProbe p, int ms) => ProbeResult(p, ServiceState.available, ms: ms);
      const gemini = KnownService.gemini, chatgpt = KnownService.chatgpt, google = KnownService.google;
      return [
        ServiceStatus(gemini, refreshing: true, probes: [ok(gemini.probes[0], 312), ok(gemini.probes[1], 280)]),
        ServiceStatus(chatgpt, seen: const SeenFrom('2.179.164.204', 'IR'), probes: [
          ServiceChecker.read(chatgpt.probes[0], 'ChatGPT', const ProbeAnswer(403, contentType: 'text/html')),
          ServiceChecker.read(
              chatgpt.probes[1],
              'ChatGPT',
              const ProbeAnswer(403,
                  reason: 'Forbidden',
                  contentType: 'application/json',
                  body: '{"error": {"code": "unsupported_country_region_territory", "message": "Country, region, '
                      'or territory not supported", "type": "request_forbidden"}}')),
        ]),
        ServiceStatus(google, probes: [
          ok(google.probes[0], 210),
          ServiceChecker.read(
              google.probes[1],
              'Google',
              const ProbeAnswer(403,
                  reason: 'Forbidden',
                  contentType: 'text/html; charset=UTF-8',
                  body: '<title>Error 403 (Forbidden)!!1</title><p><b>403.</b> <ins>That’s an error.</ins><p>Your '
                      'client does not have permission to get URL <code>/v1beta1/projects</code> from this server. '
                      '<ins>That’s all we know.</ins>')),
          ok(google.probes[2], 230),
          ProbeResult(google.probes[3], ServiceState.unreachable, failure: LeakFailure.from(TimeoutException('x'))),
        ]),
      ];
    }

    Future<void> pumpServices(WidgetTester tester, Size size, List<ServiceStatus> statuses,
        {required bool compact}) async {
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
              padding: const EdgeInsets.all(16),
              child: ServiceLeakList(compact: compact, statuses: statuses),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    testWidgets('well-known services show each address\'s answer and where they see you', (tester) async {
      await tester.runAsync(loadFonts);
      await pumpServices(tester, const Size(760, 760), services(), compact: false);
      expect(find.text('Available'), findsOneWidget);
      expect(find.text('Blocked'), findsNWidgets(2));
      // ChatGPT: being seen from Iran explains it best.
      expect(find.text('Seen from Iran'), findsOneWidget);
      expect(find.textContaining('Seen from IR', findRichText: true), findsOneWidget);
      // Google: the refusal comes before the timeout.
      expect(find.text('Blocked for your location'), findsOneWidget);
      for (final host in ['chatgpt.com', 'api.openai.com', 'firebase.googleapis.com', 'developer.android.com']) {
        expect(find.text(host), findsOneWidget, reason: host);
      }
      expect(find.text('312 ms'), findsOneWidget);

      await tester.tap(find.text('Details').first);
      await tester.pump();
      expect(find.textContaining('unsupported_country_region_territory'), findsOneWidget);
      await shot(tester, 'services_desktop');

      await pumpServices(tester, const Size(375, 900), services(), compact: true);
      expect(find.text('Firebase & Google services'), findsOneWidget);
      await shot(tester, 'services_phone');

      // Before the first answers: every address waits.
      await pumpServices(tester, const Size(375, 700), [for (final s in KnownService.all) ServiceStatus(s)],
          compact: true);
      expect(find.text('Checking…'), findsNWidgets(3));
      expect(find.byIcon(Icons.more_horiz), findsNWidgets(8));
    });
  });
}
