// The Speed test screen and Home tile at phone and desktop widths, driven by
// a scripted engine: a whole test, the server picker, a failure. Any layout
// overflow fails the test.
//
// Set IRNET_SCREENSHOTS=/some/dir to also save PNGs of each state:
//   IRNET_SCREENSHOTS=/tmp/shots flutter test test/speed_ui_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_math.dart';
import 'package:ir_net/speedtest/speed_server.dart';
import 'package:ir_net/ui/sections.dart';
import 'package:ir_net/ui/speed_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

SpeedServer _server(String id, String sponsor, String city, String host, int km) => SpeedServer(
      kind: SpeedServerKind.ookla,
      id: id,
      sponsor: sponsor,
      city: city,
      country: 'Iran',
      countryCode: 'IR',
      host: '$host.prod.hosts.ooklaserver.net:8080',
      label: '$host:8080',
      distanceKm: km,
    );

final _irancell = _server('4317', 'Irancell', 'Tehran', 'speedtest1.irancell.ir', 82);
final _asiatech = _server('61326', 'Asiatech', 'Tehran', 'speedtest.asiatech.com', 82);
final _vip = _server('71431', 'VIP Host', 'Qom', 'speedtest-qom.viphost.cloud', 3);

/// Plays a test out on fake time; [failDownload] makes the download fail.
class ScriptedEngine extends SpeedTestEngine {
  ScriptedEngine({this.failDownload = false});
  final bool failDownload;

  static const latency = {'4317': 23.0, '61326': 31.0, '71431': 48.0, 'cloudflare': 95.0};

  @override
  Future<List<SpeedServer>> fetchServers({String? search, int limit = 10, SpeedCancelToken? cancel}) async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final all = [_vip, _irancell, _asiatech];
    final q = search?.toLowerCase() ?? '';
    return [for (final s in all) if (q.isEmpty || s.sponsor.toLowerCase().contains(q)) s];
  }

  @override
  Future<ServerProbe> probe(SpeedServer server, {int samples = 2, SpeedCancelToken? cancel}) async {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    return ServerProbe(server.isCloudflare ? server.withEdge('FRA') : server, latency: latency[server.id]);
  }

  @override
  Future<List<ServerProbe>> probeAll(List<SpeedServer> servers, {SpeedCancelToken? cancel}) async =>
      SpeedTestEngine.sortProbes(await Future.wait([for (final s in servers) probe(s)]));

  @override
  Future<LatencyStats> measureLatency(SpeedServer server,
      {void Function(double ms, int index)? onSample, SpeedCancelToken? cancel, int? count}) async {
    final samples = server.isCloudflare
        ? const [97.0, 95.0, 99.0, 96.0, 98.0]
        : const [24.0, 27.0, 23.0, 31.0, 25.0, 24.0, 29.0, 23.0, 26.0, 24.0].take(count ?? 10).toList();
    for (var i = 0; i < samples.length; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      cancel?.check();
      onSample?.call(samples[i], i);
    }
    return LatencyStats.of(samples)!;
  }

  Future<ThroughputResult> _phase(double target, void Function(ThroughputProgress)? onProgress,
      SpeedCancelToken? cancel, {bool fail = false}) async {
    final series = <double>[];
    var bytes = 0;
    for (var i = 0; i <= 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      cancel?.check();
      if (fail && i == 3) throw const SpeedTestHttpError(500, 'Internal Server Error');
      if (i < 2) {
        onProgress?.call(const ThroughputProgress(progress: 0, bytes: 0, connecting: true));
        continue;
      }
      final current = target * (0.6 + 0.4 * (1 - 1 / (i / 4 + 1))) * (1 + 0.08 * ((i * 7) % 5 - 2) / 2);
      series.add(current);
      bytes += (current * 1e6 / 8 * 0.2).round();
      onProgress?.call(ThroughputProgress(progress: (i - 1) / 49, bytes: bytes, current: current, result: target));
    }
    return ThroughputResult(mbps: target, bytes: bytes, series: series);
  }

  @override
  Future<ThroughputResult> download(SpeedServer server,
          {void Function(ThroughputProgress)? onProgress, SpeedCancelToken? cancel}) =>
      _phase(48.6, onProgress, cancel, fail: failDownload);

  @override
  Future<ThroughputResult> upload(SpeedServer server,
          {void Function(ThroughputProgress)? onProgress, SpeedCancelToken? cancel}) =>
      _phase(12.4, onProgress, cancel);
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
  setUpAll(() async {
    // The global AppBloc creates a system-tray window handle on construction.
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
  });

  Future<void> setUp(
    WidgetTester tester, {
    bool failDownload = false,
    // The VPN's local proxy, password included: only host and port show.
    String proxy = 'irnet:not-a-real-password@127.0.0.1:10809',
  }) async {
    await tester.runAsync(() async {
      await _loadFonts();
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({});
    });
    bloc.speed = SpeedTestBloc(
      proxy: () => proxy,
      via: () => 'VPN Frankfurt · Germany',
      engine: (_) => ScriptedEngine(failDownload: failDownload),
    );
  }

  /// [width] of the section's column; the page scrolls.
  Future<void> pumpPage(WidgetTester tester, Size size, Widget child, {double padding = 16}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: SingleChildScrollView(padding: EdgeInsets.all(padding), child: child),
        ),
      ),
    ));
    await tester.pump();
  }

  /// Advances fake time in frames, so animations and the test both move.
  Future<void> run(WidgetTester tester, Duration total) async {
    for (var t = Duration.zero; t < total; t += const Duration(milliseconds: 100)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('Phone: a whole test, live phases, results and the server picker', (tester) async {
    await setUp(tester);
    await pumpPage(
      tester,
      const Size(390, 1500),
      const Column(children: [SpeedSection(compact: true), SizedBox(height: 16), SpeedSummaryCard()]),
    );

    expect(find.text('Automatic'), findsOneWidget);
    expect(find.text('Through proxy 127.0.0.1:10809'), findsOneWidget);
    expect(find.textContaining('not-a-real-password'), findsNothing, reason: 'the proxy password never shows');
    expect(find.text('Start test'), findsOneWidget);
    expect(find.text('READY'), findsOneWidget);
    expect(find.text('Run test'), findsOneWidget, reason: 'the Home tile');
    await _shot(tester, 'speed_phone_idle');

    await tester.tap(find.text('Start test'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('FINDING SERVER'), findsOneWidget);
    expect(find.text('Stop'), findsNWidgets(2), reason: 'screen and Home tile');
    await _shot(tester, 'speed_phone_finding');

    // Server found, ping measured; the download is under way.
    await run(tester, const Duration(seconds: 4));
    expect(bloc.speed.value.phase, SpeedPhase.download);
    expect(find.text('Irancell'), findsOneWidget, reason: 'lowest ping, not nearest (VIP Host)');
    expect(find.text('speedtest1.irancell.ir:8080'), findsOneWidget);
    expect(find.descendant(of: find.byType(SpeedGaugeCard), matching: find.text('DOWNLOAD')), findsOneWidget);
    expect(find.text('23'), findsWidgets, reason: 'fastest ping');
    expect(find.text('Downloading over 6 connections'), findsOneWidget);
    await _shot(tester, 'speed_phone_download');

    await run(tester, const Duration(seconds: 19));
    expect(bloc.speed.value.phase, SpeedPhase.done);
    expect(find.text('48.6'), findsWidgets);
    expect(find.text('12.4'), findsWidgets);
    expect(find.text('Test again'), findsOneWidget);
    expect(find.text('Irancell · Tehran'), findsOneWidget, reason: 'history row');
    expect(find.text('Irancell · Tehran · just now'), findsOneWidget, reason: 'Home tile');
    expect(find.textContaining('VPN Frankfurt · Germany'), findsOneWidget);
    expect(bloc.speed.historyValue.single.download, 48.6);
    await _shot(tester, 'speed_phone_done');

    // Change the server: the picker times them all, the choice sticks.
    await tester.tap(find.text('Change'));
    await run(tester, const Duration(seconds: 1));
    expect(find.text('Speed test server'), findsOneWidget);
    expect(find.text('23 ms'), findsOneWidget);
    expect(find.text('Cloudflare'), findsOneWidget);
    expect(find.text('Frankfurt (FRA), Germany'), findsOneWidget);
    await _shot(tester, 'speed_picker');
    await tester.tap(find.text('Asiatech'));
    await run(tester, const Duration(milliseconds: 500));
    expect(find.text('Speed test server'), findsNothing);
    expect(bloc.speed.selectedValue, _asiatech);
    expect(find.text('Chosen by you'), findsNothing, reason: 'still showing the finished test');
    await tester.tap(find.text('Test again'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Asiatech'), findsOneWidget);
    expect(find.text('Chosen by you'), findsOneWidget);

    // Stop halfway: what was measured stays.
    await run(tester, const Duration(seconds: 3));
    await tester.tap(find.text('Stop').first);
    await run(tester, const Duration(milliseconds: 500));
    expect(bloc.speed.value.phase, SpeedPhase.cancelled);
    expect(find.text('Stopped'), findsWidgets);
    expect(bloc.speed.historyValue, hasLength(1), reason: 'a stopped test isn\'t kept');
    await _shot(tester, 'speed_phone_stopped');
  });

  testWidgets('Home tile: ping on its own, without a speed test, checked again on request', (tester) async {
    await setUp(tester);
    await pumpPage(tester, const Size(390, 600), const SpeedSummaryCard());
    expect(find.text('—'), findsNWidgets(3), reason: 'nothing measured yet');

    unawaited(bloc.speed.checkPing());
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('checking…'), findsOneWidget);
    await run(tester, const Duration(seconds: 2));
    expect(find.text('95'), findsOneWidget, reason: 'the fastest of five to Cloudflare');
    expect(find.text('Cloudflare · Frankfurt (FRA)'), findsOneWidget, reason: 'named after the edge that answered');
    expect(find.text('—'), findsNWidgets(2), reason: 'download and upload need a test');
    expect(bloc.speed.historyValue, isEmpty, reason: 'no speed test ran');
    await _shot(tester, 'speed_home_ping');

    // Refresh: the old value stays (dimmed) until the new one is in.
    unawaited(bloc.speed.checkPing());
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('95'), findsOneWidget);
    expect(find.text('checking…'), findsOneWidget);
    await run(tester, const Duration(seconds: 2));
    expect(find.text('checking…'), findsNothing);

    // With a server chosen for the speed test, ping goes there.
    await bloc.speed.select(_irancell);
    unawaited(bloc.speed.checkPing());
    await run(tester, const Duration(seconds: 2));
    expect(find.text('23'), findsOneWidget);
    expect(find.text('Irancell · Tehran'), findsOneWidget);
  });

  testWidgets('a speed test stops a ping check and leaves its own ping on the Home tile', (tester) async {
    await setUp(tester);
    await bloc.speed.select(_irancell);
    await pumpPage(tester, const Size(390, 600), const SpeedSummaryCard());
    unawaited(bloc.speed.checkPing());
    await tester.pump();
    unawaited(bloc.speed.start());
    await tester.pump();
    expect(bloc.speed.quickPingValue.checking, isFalse, reason: 'the test measures ping itself');
    unawaited(bloc.speed.checkPing());
    expect(bloc.speed.quickPingValue.checking, isFalse, reason: 'no check while a test runs');
    await run(tester, const Duration(seconds: 2));
    expect(bloc.speed.quickPingValue.ms, 23, reason: 'the test\'s ping');
    bloc.speed.cancel();
    await run(tester, const Duration(milliseconds: 500));
  });

  testWidgets('a long proxy address is cut short on a narrow phone, not overflowing', (tester) async {
    // A Windows system proxy can have a long host name.
    await setUp(tester, proxy: 'proxy-gateway.headquarters.corporate-network.example.com:3128');
    await pumpPage(tester, const Size(320, 1300), const SpeedSection(compact: true));
    final label = find.textContaining('Through proxy proxy-gateway');
    expect(label, findsOneWidget);
    expect(tester.widget<Text>(label).overflow, TextOverflow.ellipsis);
    final card = tester.getRect(find.ancestor(of: label, matching: find.byType(Wrap)));
    expect(tester.getRect(label).right, lessThanOrEqualTo(card.right));
    await _shot(tester, 'speed_phone_long_proxy');
  });

  testWidgets('A failed download explains itself and keeps the ping', (tester) async {
    await setUp(tester, failDownload: true);
    await bloc.speed.select(_irancell);
    await pumpPage(tester, const Size(390, 1300), const SpeedSection(compact: true));
    await tester.tap(find.text('Start test'));
    await run(tester, const Duration(seconds: 3));
    expect(bloc.speed.value.phase, SpeedPhase.failed);
    expect(find.text('Server error (500)'), findsWidgets);
    expect(find.textContaining('Irancell (speedtest1.irancell.ir:8080) answered with an error during the download'),
        findsOneWidget);
    expect(find.text('HTTP 500 Internal Server Error'), findsOneWidget);
    expect(bloc.speed.historyValue.single.error, 'Server error (500)', reason: 'the ping was measured');
    await _shot(tester, 'speed_phone_failed');
  });

  testWidgets('Desktop: two columns when there is room, one when not', (tester) async {
    await setUp(tester);
    // The section inside the desktop shell: 1180 px window, 240 px sidebar.
    await pumpPage(tester, const Size(940, 1000), const SpeedSection(), padding: 20);
    await tester.tap(find.text('Start test'));
    await run(tester, const Duration(seconds: 23));
    expect(bloc.speed.value.phase, SpeedPhase.done);
    final gauge = tester.getRect(find.byType(SpeedGaugeCard));
    final server = tester.getRect(find.byType(SpeedServerCard));
    expect(server.left, greaterThan(gauge.right), reason: 'side by side');
    await _shot(tester, 'speed_desktop_wide');

    // The default 1000 px window leaves 720 px: one column.
    await pumpPage(tester, const Size(760, 1300), const SpeedSection(), padding: 20);
    await tester.pump();
    final g = tester.getRect(find.byType(SpeedGaugeCard));
    final s = tester.getRect(find.byType(SpeedServerCard));
    expect(g.top, greaterThan(s.bottom), reason: 'stacked');
    await _shot(tester, 'speed_desktop_narrow');

    // The Home tile with the last result.
    await pumpPage(tester, const Size(520, 260), const SpeedSummaryCard(), padding: 20);
    expect(find.text('48.6'), findsOneWidget);
    expect(find.textContaining('Irancell · Tehran · just now'), findsOneWidget);
    await _shot(tester, 'speed_home_tile');
  });
}
