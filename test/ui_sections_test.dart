// Renders the Network quality and Data usage sections in the real app shell
// with seeded data, interacts with them, and fails on any layout overflow.
//
// Set IRNET_SCREENSHOTS=/some/dir to also save PNGs of each state:
//   IRNET_SCREENSHOTS=/tmp/shots flutter test test/ui_sections_test.dart

import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/call_devices_bloc.dart';
import 'package:ir_net/data/app_database.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:ir_net/data/known_service.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/quality_store.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/data/usage.dart';
import 'package:ir_net/data/usage_store.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/ui/call_device_widgets.dart';
import 'package:ir_net/ui/call_widgets.dart';
import 'package:ir_net/ui/charts.dart';
import 'package:ir_net/ui/connection_widgets.dart';
import 'package:ir_net/ui/contact_widgets.dart';
import 'package:ir_net/ui/export_widgets.dart';
import 'package:ir_net/ui/nav_shell.dart';
import 'package:ir_net/ui/quality_widgets.dart';
import 'package:ir_net/ui/shield_widgets.dart';
import 'package:ir_net/ui/speed_widgets.dart';
import 'package:ir_net/ui/sections.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/ui/vpn_widgets.dart';
import 'package:ir_net/usage_bloc.dart';
import 'package:ir_net/utils/ip_enricher.dart';
import 'package:ir_net/utils/file_delivery.dart';
import 'package:ir_net/utils/image_clipboard.dart';
import 'package:ir_net/utils/ip_tools.dart';
import 'package:ir_net/utils/call_monitor.dart';
import 'package:ir_net/utils/quality_monitor.dart';
import 'package:ir_net/utils/quality_report_pdf.dart';
import 'package:ir_net/utils/service_checker.dart';
import 'package:ir_net/utils/time_utils.dart';
import 'package:ir_net/utils/usage_collectors.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/call_fakes.dart';
import 'support/quality_seed.dart';

/// Keeps exported files in memory instead of writing to Downloads.
class RecordingDelivery extends FileDelivery {
  RecordingDelivery({this.share = false});
  final bool share;
  final files = <String, Uint8List>{};
  final opened = <String>[];
  final revealed = <String>[];

  @override
  bool get sharesFiles => share;

  @override
  Future<DeliveredFile> deliver(String name, Uint8List bytes, {required String mimeType, String? subject}) async {
    files[name] = bytes;
    return DeliveredFile('/Users/test/Downloads/$name', shared: share);
  }

  @override
  Future<void> open(String path) async => opened.add(path);

  @override
  Future<void> reveal(String path) async => revealed.add(path);
}

/// Keeps copied images (as PNGs) instead of touching the system clipboard.
class RecordingClipboard extends ImageClipboard {
  final copies = <({int width, int height, Uint8List png, String name})>[];

  @override
  Future<void> copy(ui.Image image, {required String name}) async {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    copies.add((width: image.width, height: image.height, png: png!.buffer.asUint8List(), name: name));
  }
}

class IdleCollector extends UsageCollector {
  @override
  String get source => 'nettop';

  @override
  Stream<List<FlowDelta>> start() => const Stream.empty();

  @override
  Future<void> stop() async {}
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

Future<void> _seedUsage(UsageStore store, DateTime now) async {
  final rnd = Random(3);
  final ips = <(String, IpKind, String?, String?, String?, String?)>[
    ('142.250.27.190', IpKind.public, 'ra-in-f190.1e100.net', 'US', 'United States', 'Google LLC'),
    ('149.154.167.91', IpKind.public, null, 'NL', 'The Netherlands', 'Telegram Messenger Inc'),
    ('52.112.124.211', IpKind.public, null, 'NL', 'The Netherlands', 'Microsoft Azure Cloud (westeurope)'),
    ('104.18.32.47', IpKind.public, null, 'US', 'United States', 'Cloudflare, Inc.'),
    ('35.186.224.25', IpKind.public, '25.224.186.35.bc.googleusercontent.com', 'US', 'United States', 'Google LLC'),
    ('17.57.146.20', IpKind.public, null, 'US', 'United States', 'Apple Inc.'),
    ('194.32.214.16', IpKind.public, 'hosted-by.webdade.cloud', 'IR', 'Iran', 'Web Dadeh Paydar Co (Ltd)'),
    ('151.101.1.140', IpKind.public, null, 'DE', 'Germany', 'Fastly, Inc.'),
    ('198.18.0.22', IpKind.fakeIp, null, null, null, null),
  ];
  await store.saveIpDetails([
    for (final (ip, kind, host, cc, country, org) in ips)
      IpDetails(ip: ip, kind: kind, host: host, countryCode: cc, country: country, org: org, updatedAt: now),
  ]);
  final flows = <(String, String, InterfaceKind, int)>[
    ('Google Chrome', '142.250.27.190', InterfaceKind.tunnel, 900000),
    ('Google Chrome', '104.18.32.47', InterfaceKind.tunnel, 420000),
    ('Google Chrome', '151.101.1.140', InterfaceKind.tunnel, 160000),
    ('Telegram', '149.154.167.91', InterfaceKind.tunnel, 380000),
    ('Microsoft Teams', '52.112.124.211', InterfaceKind.tunnel, 260000),
    ('Spotify', '35.186.224.25', InterfaceKind.tunnel, 520000),
    ('ChatGPT', '198.18.0.22', InterfaceKind.tunnel, 120000),
    ('Apple Push Notifications', '17.57.146.20', InterfaceKind.tunnel, 9000),
    ('IRNet', '142.250.27.190', InterfaceKind.tunnel, 7000),
    ('V2Box', '194.32.214.16', InterfaceKind.physical, 3000000),
  ];
  final counts = <UsageKey, (int, int)>{};
  final midnight = DateTime(now.year, now.month, now.day);
  final start = minuteStart(midnight.subtract(const Duration(hours: 20)));
  for (var ts = start; ts < minuteStart(now); ts += 60) {
    final hour = DateTime.fromMillisecondsSinceEpoch(ts * 1000).hour;
    final activity = (hour >= 9 && hour <= 23) ? 1.0 : 0.15;
    for (final (app, ip, iface, scale) in flows) {
      if (rnd.nextDouble() > 0.35) continue;
      final rx = (scale * activity * (0.2 + rnd.nextDouble())).round();
      counts[UsageKey(ts, app, ip, iface)] = (rx, (rx * (0.05 + rnd.nextDouble() * 0.2)).round());
    }
  }
  await store.add(counts);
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

/// ChatGPT refuses, seen from Iran; the other services accept.
class _ScriptedServices extends ServiceChecker {
  int calls = 0;

  @override
  Future<ServiceStatus> check(KnownService service, {String? proxy}) async {
    calls++;
    final blocked = service.id == 'chatgpt';
    return ServiceStatus(service,
        seen: service.traceUrl == null
            ? null
            : (blocked ? const SeenFrom('2.179.164.204', 'IR') : const SeenFrom('45.76.91.5', 'DE')),
        probes: [
          for (final (i, probe) in service.probes.indexed)
            blocked
                ? ProbeResult(probe, ServiceState.blocked, failure: LeakFailure.refused('ChatGPT', 'HTTP 403'))
                : ProbeResult(probe, ServiceState.available, ms: 120 + 37 * i),
        ]);
  }
}

void main() {
  late Database db;

  setUpAll(() async {
    sqfliteFfiInit();
    // The global AppBloc creates a system-tray window handle on construction.
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
  });

  Future<void> setUpBlocs(WidgetTester tester) async {
    // No microphone, speaker or camera here: fakes that open at once (made on
    // the test's clock, outside runAsync, like the widgets that use them).
    bloc.devices = CallDevicesBloc(
      audio: FakeDeviceAudio(),
      camera: FakeDeviceCamera(),
      refreshEvery: const Duration(hours: 1),
    );
    await tester.runAsync(() async {
      await _loadFonts();
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({'flutter.qualityMonitoring': false});
      db = await AppDatabase.openAt(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
      final now = DateTime.now();
      await seedQuality(QualityStore(db), now);
      await _seedUsage(UsageStore(db), now);

      // Live probes over the last two minutes, with a few losses and a spike.
      var clock = now.subtract(const Duration(seconds: 118));
      final monitor = QualityMonitor(
        udp: ScriptedProber((i) => i % 17 == 5 ? null : (i % 23 == 0 ? 260 : 98 + (i * 37 % 19))),
        http: ScriptedProber((i) => i == 3 ? null : 118 + (i * 13 % 9)),
        clock: () => clock,
      );
      bloc.quality = QualityBloc(monitor: monitor, database: () async => db, callTester: InstantCallTester());
      bloc.usage = UsageBloc(
        httpClient: () => throw UnimplementedError(),
        collectorFactory: IdleCollector.new,
        database: () async => db,
        lookup: (_) async => const IpBatchResult([]),
        reverse: null,
      );
      await bloc.quality.initialize();
      await bloc.usage.initialize();
      bloc.quality.onIpLookup({
        'query': '172.233.41.190',
        'country': 'The Netherlands',
        'countryCode': 'NL',
        'regionName': 'North Holland',
        'city': 'Amsterdam',
        'isp': 'Akamai Technologies, Inc.',
      });
      for (var i = 0; i < 60; i++) {
        await monitor.runTick();
        clock = clock.add(const Duration(seconds: 2));
      }
      await bloc.quality.reload();
      await bloc.usage.reload();
    });
  }

  Future<void> tearDownBlocs(WidgetTester tester) async {
    final devices = bloc.devices.dispose();
    await tester.pump();
    await devices;
    await tester.runAsync(() async {
      await bloc.quality.dispose();
      await bloc.usage.dispose();
      await db.close();
    });
  }

  Future<void> pumpShell(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(theme: buildAppTheme(), debugShowCheckedModeBanner: false, home: const AppShell()),
    ));
    await tester.pump();
  }

  /// Lets real async work (database reloads triggered by navigation) finish,
  /// then renders twice: newly mounted StreamBuilders get their replayed value
  /// one frame after they subscribe.
  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('Network quality section: live card, comparison, history, hover', (tester) async {
    await setUpBlocs(tester);
    // The app's default window width (main.dart opens 1000 × 780).
    await pumpShell(tester, const Size(1000, 2000));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);

    expect(find.byType(QualitySection), findsOneWidget);
    expect(find.text('Amsterdam, The Netherlands'), findsWidgets);
    expect(find.text('COMPARE SERVERS'), findsOneWidget);
    expect(find.text('Hetzner DE #2'), findsOneWidget, reason: 'user label replaces the place');
    expect(find.text('Istanbul, Turkey'), findsOneWidget);
    expect(find.text('NOW'), findsOneWidget);
    expect(find.text('LIVE'), findsNothing, reason: 'monitor is paused in this test');
    expect(find.text('ONLINE CALLS'), findsNothing, reason: 'in the Call quality section');
    await _shot(tester, 'quality_desktop');

    // Hover the history chart: the tooltip lists every series at that time.
    final chart = find.byType(QualityHistoryChart);
    final box = tester.getRect(chart);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: box.center);
    await mouse.moveTo(Offset(box.left + box.width * 0.42, box.top + 60));
    await tester.pump();
    expect(find.byType(ChartTooltip), findsOneWidget);
    expect(find.text('Packet loss'), findsWidgets);
    await _shot(tester, 'quality_hover');
    await mouse.removePointer();

    // Group by location, select a row → history scoped to it.
    await tester.tap(find.text('By location'));
    await settle(tester);
    expect(find.text('COMPARE LOCATIONS'), findsOneWidget);
    await tester.tap(find.text('Istanbul, Turkey'));
    await settle(tester);
    expect(find.text('HISTORY · ISTANBUL, TURKEY'), findsOneWidget);

    // Table twin of the chart.
    await tester.tap(find.text('Table'));
    await tester.pump();
    expect(find.text('SCORE'), findsWidgets);
    await _shot(tester, 'quality_table');

    // A maximised window gets the full comparison table.
    tester.view.physicalSize = const Size(1500, 2000);
    await tester.tap(find.text('By server'));
    await settle(tester);
    expect(find.text('MEASURED'), findsOneWidget, reason: 'column header of the wide table');
    await _shot(tester, 'quality_wide');

    await tearDownBlocs(tester);
  });

  testWidgets('Call quality section: devices, a call test and monitoring a call', (tester) async {
    await setUpBlocs(tester);
    // A steady path, 600 ms with no replies at 5.2 s and a slow reply now and then.
    final path = ScriptedCallTester((seq) => seq >= 52 && seq < 58 ? null : (seq % 40 == 17 ? 310 : 64.0 + seq % 7));
    bloc.quality.callMonitor = CallMonitor(
      tester: path,
      micros: () => tester.binding.clock.now().microsecondsSinceEpoch,
    );
    await pumpShell(tester, const Size(1100, 2400));
    await tester.tap(find.text('Call quality').first);
    await settle(tester);
    expect(find.byType(CallQualitySection), findsOneWidget);

    // The devices open while the section is on screen.
    final audio = bloc.devices.audio as FakeDeviceAudio;
    final camera = bloc.devices.camera as FakeDeviceCamera;
    expect(audio.micOpen, builtInMic);
    expect(audio.speakerOpen, builtInSpeaker);
    expect(camera.openNow, 1);
    expect(find.text('YOUR DEVICES'), findsOneWidget);
    expect(find.text('FaceTime HD Camera'), findsOneWidget);
    expect(find.text('1280×720'), findsOneWidget);
    expect(find.text('30 fps'), findsOneWidget);
    expect(find.text('ONLINE CALLS'), findsOneWidget);
    expect(find.text('Run a call test to check bandwidth for video'), findsOneWidget,
        reason: 'no test on the current server yet');
    expect(find.text('DURING A CALL'), findsOneWidget);
    await _shot(tester, 'calls_desktop');

    // Another microphone, from its picker.
    await tester.tap(find.text('MacBook Pro Microphone').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Jabra Evolve2 65').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await settle(tester);
    expect(audio.micOpen, headsetMic);
    expect(find.text('MacBook Pro Microphone'), findsNothing);

    // A simulated call on the current server.
    await tester.tap(find.text('Test a call'));
    await settle(tester);
    expect(find.text('LAST CALL TEST'), findsOneWidget);
    expect(find.textContaining('Full HD 1080p'), findsWidgets);
    await _shot(tester, 'calls_test');

    // Monitoring a call, second by second, until it's stopped.
    await tester.tap(find.text('Start monitoring'));
    for (var i = 0; i < 48; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.text('Stop'), findsOneWidget);
    expect(find.text('00:12'), findsOneWidget);
    expect(find.byType(CallMonitorChart), findsOneWidget);
    expect(find.text('LATEST DROPOUTS'), findsOneWidget);
    expect(find.textContaining('600 ms with no audio'), findsOneWidget);
    expect(find.text('Last 30 s'), findsNWidgets(2), reason: 'voice and video');
    await _shot(tester, 'calls_monitor');

    await tester.tap(find.text('Stop'));
    await tester.pump(const Duration(milliseconds: 1500));
    expect(find.textContaining('Stopped. The numbers above cover the whole'), findsOneWidget);
    expect(find.text('Start monitoring'), findsOneWidget);
    expect(path.closed, isTrue);
    final sent = path.sent;
    await tester.pump(const Duration(seconds: 2));
    expect(path.sent, sent);

    // A muted speaker says so before the chime is played.
    audio.level = const OutputLevel(muted: true);
    await tester.runAsync(() async {});
    bloc.devices.refreshDevices();
    await tester.pump();
    await tester.pump();
    expect(find.text('Muted'), findsOneWidget);
    expect(find.text('The sound is muted: turn it on to hear the chime'), findsOneWidget);
    expect(find.text('1 needs a look'), findsOneWidget);
    await _shot(tester, 'calls_muted');

    // Leaving the section lets go of the devices.
    await tester.tap(find.byTooltip('Back to Overview'));
    await settle(tester);
    expect(audio.micOpen, isNull);
    expect(audio.speakerOpen, isNull);
    expect(camera.openNow, 0);
    await tearDownBlocs(tester);
  });

  testWidgets('A new connection shows "Measuring" until there are enough probes for a verdict', (tester) async {
    await setUpBlocs(tester);
    final monitor = bloc.quality.monitor;
    await tester.runAsync(() async {
      // The VPN just connected: a server never seen before, a few probes in.
      bloc.quality.onIpLookup({
        'query': '198.51.100.20',
        'country': 'Finland',
        'countryCode': 'FI',
        'regionName': 'Uusimaa',
        'city': 'Helsinki',
        'isp': 'Example Oy',
      });
      await bloc.quality.setEnabled(true); // probes once right away
      for (var i = 0; i < 3; i++) {
        await monitor.runTick();
      }
      await bloc.quality.reload();
    });
    await pumpShell(tester, const Size(1500, 2000));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);

    expect(find.text('LIVE'), findsOneWidget);
    expect(find.text('Helsinki, Finland'), findsWidgets);
    expect(find.text('Measuring'), findsNWidgets(2), reason: 'the score and the server\'s row');
    expect(find.textContaining('Measuring this connection ('), findsOneWidget);
    final live = bloc.quality.currentLive!;
    expect(live.recent.score, isNotNull, reason: 'there is a score, but not enough behind it');
    expect(live.verdict, isNull);
    expect(
      find.descendant(of: find.byType(QualityLiveCard), matching: find.text(live.recent.score!.grade.label)),
      findsNothing,
    );
    await _shot(tester, 'quality_measuring');

    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await monitor.runTick();
      }
    });
    await settle(tester);
    expect(find.text('Measuring'), findsNothing, reason: '15 probes: the verdict is in, the row follows');
    expect(
      find.descendant(
          of: find.byType(QualityLiveCard), matching: find.text(bloc.quality.currentLive!.verdict!.grade.label)),
      findsOneWidget,
    );
    await _shot(tester, 'quality_measured');

    await tearDownBlocs(tester);
  });

  testWidgets('Server comparison lists the five most recent servers', (tester) async {
    await setUpBlocs(tester);
    // Four more servers, measured for a minute 20–23 hours ago: older than
    // the three seeded ones, which cover the last 24 hours back to back.
    await tester.runAsync(() async {
      final store = QualityStore(db);
      final now = DateTime.now();
      const places = [
        ('Paris', 'France', 'FR'),
        ('London', 'United Kingdom', 'GB'),
        ('Stockholm', 'Sweden', 'SE'),
        ('Warsaw', 'Poland', 'PL'),
      ];
      for (final (i, (city, country, code)) in places.indexed) {
        final ip = '203.0.${113 + i}.1'; // four subnets: four servers
        await store.touchServer(ServerInfo(ip: ip, city: city, country: country, countryCode: code), now);
        final minute = QualityWindow(minuteStart(now) - (20 + i) * 3600, ip)..ticks = 30;
        for (var j = 0; j < 30; j++) {
          minute.udp.addReply(90.0 + j);
        }
        await store.saveWindows([minute]);
      }
      await bloc.quality.reload();
    });
    await pumpShell(tester, const Size(1000, 2000));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);

    expect(find.text('Istanbul, Turkey'), findsOneWidget);
    expect(find.text('Paris, France'), findsOneWidget);
    expect(find.text('London, United Kingdom'), findsOneWidget);
    expect(find.text('Stockholm, Sweden'), findsNothing, reason: 'sixth most recent');
    expect(find.text('Warsaw, Poland'), findsNothing);
    expect(find.text('5 most recent · tap a row to chart it'), findsOneWidget);

    await tester.tap(find.text('Show all 7'));
    await tester.pump();
    expect(find.text('Stockholm, Sweden'), findsOneWidget);
    expect(find.text('Warsaw, Poland'), findsOneWidget);
    expect(find.text('Tap a row to chart it'), findsOneWidget);

    // A selected row stays listed when the list collapses again.
    await tester.tap(find.text('Warsaw, Poland'));
    await settle(tester);
    expect(find.text('HISTORY · WARSAW, POLAND'), findsOneWidget);
    await tester.tap(find.text('Show last 5'));
    await tester.pump();
    expect(find.text('Warsaw, Poland'), findsOneWidget);
    expect(find.text('Stockholm, Sweden'), findsNothing);
    await _shot(tester, 'quality_recent_servers');

    await tearDownBlocs(tester);
  });

  testWidgets('Server comparison shows the exit IPs of one subnet as one row', (tester) async {
    await setUpBlocs(tester);
    await tester.runAsync(() async {
      await seedRotatingVpn(QualityStore(db), DateTime.now());
      await bloc.quality.reload();
    });
    await pumpShell(tester, const Size(1000, 2000));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);

    const pccw = '205.252.135.0/24 · $rotatingVpnIps IPs · PCCW Global (HK) Limited';
    expect(find.text('Frankfurt am Main, Germany'), findsOneWidget);
    expect(find.text(pccw), findsOneWidget);
    expect(find.text('94.20.159.0/24 · 2 IPs · Delta Telecom'), findsOneWidget);
    expect(find.text('Show all 6'), findsOneWidget, reason: '3 seeded servers + Frankfurt + two Baku subnets');
    await _shot(tester, 'quality_subnet_rows');

    // Naming the row names the whole server.
    final row = find.ancestor(of: find.text(pccw), matching: find.byType(InkWell)).first;
    await tester.tap(find.descendant(of: row, matching: find.byTooltip('Rename')));
    await tester.pumpAndSettle();
    expect(find.text('205.252.135.0/24 · $rotatingVpnIps IPs · Frankfurt am Main, Germany'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'PCCW FRA');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle(); // dialog fade-out
    await settle(tester);
    expect(find.text('PCCW FRA'), findsOneWidget);
    expect(find.text('Frankfurt am Main, Germany'), findsNothing);
    final servers = (await tester.runAsync(() => QualityStore(db).servers()))!;
    expect(servers.entries.where((e) => e.key.startsWith('205.252.135.')).map((e) => e.value.label).toSet(),
        {'PCCW FRA'});

    await tearDownBlocs(tester);
  });

  testWidgets('Copy screenshot puts the score and history cards in one PNG', (tester) async {
    await setUpBlocs(tester);
    final clipboard = RecordingClipboard();
    ImageClipboard.instance = clipboard;
    addTearDown(() => ImageClipboard.instance = const ImageClipboard());
    await pumpShell(tester, const Size(1000, 2000));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);

    await tester.tap(find.text('Copy screenshot'));
    // Rendering and encoding the image is real async work.
    for (var i = 0; i < 60 && clipboard.copies.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await tester.pump();
    expect(find.text('Copied'), findsOneWidget);

    final copy = clipboard.copies.single;
    final cards = [
      tester.getSize(find.byType(QualityLiveCard)),
      tester.getSize(find.byType(QualityHistoryCard)),
    ];
    expect(copy.name, matches(RegExp(r'^IRNet-network-quality-\d{4}-\d\d-\d\d-\d{4}\.png$')));
    expect(copy.png.take(4), [0x89, 0x50, 0x4E, 0x47]);
    // The 1x test view renders at 2x: cards stacked 14 px apart inside 16 px
    // of padding.
    expect(copy.width, (cards[0].width * 2).ceil() + 2 * 32);
    expect(copy.height, cards.fold<int>(0, (sum, c) => sum + (c.height * 2).ceil()) + 2 * 32 + 28);
    final dir = Platform.environment['IRNET_SCREENSHOTS'];
    if (dir != null) {
      await tester.runAsync(() => File('$dir/quality_screenshot_copy.png').writeAsBytes(copy.png));
    }

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Copy screenshot'), findsOneWidget);

    await tearDownBlocs(tester);
  });

  testWidgets('Data usage section: totals, timeline, breakdown drill-down', (tester) async {
    await setUpBlocs(tester);
    await pumpShell(tester, const Size(1180, 1600));
    await tester.tap(find.text('Data usage').first);
    await settle(tester);

    expect(find.byType(UsageSection), findsOneWidget);
    expect(find.text('Google Chrome'), findsOneWidget);
    expect(find.textContaining('V2Box carried'), findsOneWidget);
    expect(find.text('V2Box'), findsOneWidget);
    expect(find.text('VPN transport · excluded from total'), findsOneWidget);
    await _shot(tester, 'usage_desktop');

    // Ranges.
    await tester.tap(find.text('60 min'));
    await settle(tester);
    expect(find.textContaining('Internet usage · 60 min'), findsOneWidget);
    await tester.tap(find.text('Today'));
    await settle(tester);

    // Domains and countries tabs.
    await tester.tap(find.textContaining('Domains'));
    await tester.pump();
    expect(find.text('1e100.net'), findsOneWidget);
    expect(find.text('Hidden by VPN (fake IP)'), findsOneWidget);
    expect(find.text('Cloudflare, Inc.'), findsOneWidget);
    await _shot(tester, 'usage_domains');
    await tester.tap(find.textContaining('Countries'));
    await tester.pump();
    expect(find.text('United States'), findsOneWidget);

    // Drill down: Chrome → its domains.
    await tester.tap(find.textContaining('Apps'));
    await tester.pump();
    await tester.tap(find.text('Google Chrome'));
    await settle(tester);
    expect(find.text('App: Google Chrome'), findsOneWidget);
    expect(find.text('1e100.net'), findsOneWidget, reason: 'switched to the domains of Chrome');
    expect(find.text('Hidden by VPN (fake IP)'), findsNothing);
    await _shot(tester, 'usage_drilldown');

    // Include VPN transport in aggregate totals. The app still has one row.
    await tester.tap(find.text('App: Google Chrome'));
    await settle(tester);
    await tester.tap(find.text('Include'));
    await settle(tester);
    await tester.tap(find.textContaining('Apps'));
    await tester.pump();
    expect(find.text('V2Box'), findsOneWidget);
    expect(find.text('VPN transport · excluded from total'), findsNothing);

    await tearDownBlocs(tester);
  });

  testWidgets('Export dialog: text summary, PDF report and CSV data', (tester) async {
    await setUpBlocs(tester);
    final fonts = (await tester.runAsync(
        () => ReportFonts.load((path) async => ByteData.sublistView(await File(path).readAsBytes()))))!;
    final delivery = RecordingDelivery();
    QualityExporter.create = () => QualityExporter(delivery: delivery, fonts: () async => fonts);
    addTearDown(() => QualityExporter.create = QualityExporter.new);
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

    /// Real async work (database, PDF) finishes between frames.
    Future<void> until(Finder finder) async {
      for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(finder, findsWidgets);
    }

    await pumpShell(tester, const Size(1000, 1400));
    await tester.tap(find.text('Network quality').first);
    await settle(tester);
    await tester.tap(find.widgetWithText(QualityExportButton, 'Export'));
    await until(find.text('Save PDF'));
    await tester.pump(const Duration(milliseconds: 300)); // dialog fade-in
    expect(find.text('Export network quality'), findsOneWidget);
    expect(find.text('Last 24 hours · All servers, compared by subnet'), findsOneWidget);
    expect(find.textContaining('3 servers · '), findsOneWidget);
    await _shot(tester, 'quality_export_dialog');

    await tester.tap(find.text('Copy text summary'));
    await tester.pump();
    expect(clipboard, startsWith('IRNet network quality report\nPeriod: Last 24 hours'));
    expect(find.text('Copied'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Copy text summary'), findsOneWidget);

    await tester.tap(find.text('Save PDF'));
    await until(find.textContaining('Saved IRNet-network-quality-'));
    final pdf = delivery.files.entries.single;
    expect(pdf.key, endsWith('.pdf'));
    expect(String.fromCharCodes(pdf.value.take(5)), '%PDF-');
    expect(find.text('/Users/test/Downloads'), findsOneWidget);
    await _shot(tester, 'quality_export_saved');
    await tester.tap(find.text('Open'));
    await tester.tap(find.text('Show in folder'));
    await tester.pump();
    expect(delivery.opened, ['/Users/test/Downloads/${pdf.key}']);
    expect(delivery.revealed, delivery.opened);

    await tester.tap(find.text('Save ZIP'));
    await until(find.textContaining('.zip'));
    expect(delivery.files.keys.last, endsWith('.zip'));

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Export network quality'), findsNothing);

    // On a phone the dialog shares instead of saving, and fits the width.
    delivery.files.clear();
    QualityExporter.create = () => QualityExporter(delivery: RecordingDelivery(share: true), fonts: () async => fonts);
    tester.view.physicalSize = const Size(360, 780);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: const Scaffold(body: Center(child: IntrinsicWidth(child: QualityExportButton()))),
      ),
    ));
    await tester.tap(find.text('Export'));
    await until(find.text('Share PDF'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Share ZIP'), findsOneWidget);
    await _shot(tester, 'quality_export_phone');
    await tester.tap(find.text('Share PDF'));
    await until(find.byType(QualityExportButton));
    for (var i = 0; i < 40 && find.text('Export network quality').evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100)); // lets the close animation run
    }
    expect(find.text('Export network quality'), findsNothing, reason: 'closes once the share sheet opens');

    await tearDownBlocs(tester);
  });

  testWidgets('Phone: swipe between tabs, and Back returns to Home instead of leaving', (tester) async {
    await setUpBlocs(tester);
    AppShell.mobileOverride = true;
    addTearDown(() => AppShell.mobileOverride = null);
    await pumpShell(tester, const Size(390, 844));
    await settle(tester);
    double page() => tester.widget<PageView>(find.byType(PageView)).controller!.page!;
    // The Connection shield ends the "Connected from" tile, with "Details".
    final hero = find.byType(ConnectionHeroCard);
    expect(find.descendant(of: hero, matching: find.textContaining('Connection shield', findRichText: true)),
        findsOneWidget);
    expect(find.descendant(of: hero, matching: find.text('Details')), findsOneWidget);
    expect(find.textContaining('Connection shield', findRichText: true), findsOneWidget,
        reason: 'not a card of its own');
    await _shot(tester, 'overview_phone');
    // Frame by frame, so page animations run to the end.
    Future<void> frames() async {
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 25));
      }
    }

    expect(page(), 0);

    // Three tabs; the other sections open from Home.
    for (final label in ['Home', 'VPN', 'Quality']) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    for (final label in ['Leaks', 'Usage', 'Speed', 'Kerio']) {
      expect(find.text(label), findsNothing, reason: label);
    }

    // Swipe left twice: VPN, then Quality.
    for (final expected in [1.0, 2.0]) {
      await tester.fling(find.byType(PageView), const Offset(-300, 0), 1500);
      await frames();
      expect(page(), expected);
    }
    expect(find.text('Network quality'), findsOneWidget);

    // Swipe right goes back one tab.
    await tester.fling(find.byType(PageView), const Offset(300, 0), 1500);
    await frames();
    expect(page(), 1);

    // The bottom bar jumps; Back from a tab returns to Home.
    await tester.tap(find.text('Quality'));
    await frames();
    expect(page(), 2);
    expect(await tester.binding.handlePopRoute(), isTrue, reason: 'handled by the app, not passed on to Android');
    await frames();
    expect(page(), 0);

    // A section without a tab opens from its Home card; Back closes it.
    await tester.tap(find.text('Site leaks').first);
    await frames();
    expect(find.byType(LeakSection), findsOneWidget);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await frames();
    expect(find.byType(LeakSection), findsNothing);
    expect(page(), 0);

    // Contact has no tab either: its card ends Home, and its rows open links.
    final opened = <Uri>[];
    ContactSection.opener = (uri) async {
      opened.add(uri);
      return true;
    };
    addTearDown(() => ContactSection.opener = openExternally);
    await tester.ensureVisible(find.byType(ContactSummaryCard));
    await tester.pump();
    await tester.tap(find.text('Contact & source code'));
    await frames();
    expect(find.byType(ContactSection), findsOneWidget);
    expect(find.text('Contact'), findsOneWidget, reason: 'the screen title');
    await _shot(tester, 'contact_phone');
    await tester.tap(find.text('m.javaherisaber@gmail.com'));
    await tester.tap(find.text('javaherisaber/ir_net'));
    await tester.pump();
    expect(opened.map((u) => u.scheme), ['mailto', 'https']);
    expect(opened.last.host, 'github.com');
    expect(await tester.binding.handlePopRoute(), isTrue);
    await frames();
    expect(find.byType(ContactSection), findsNothing);
    expect(page(), 0);

    // On Home, Back is left to Android (it closes the screen as before).
    final popScope = tester.widget(find.byWidgetPredicate((w) => w is PopScope).first) as PopScope;
    expect(popScope.canPop, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tearDownBlocs(tester);
  });

  testWidgets('Site leaks: well-known services above the monitored sites; Overview and phone count both',
      (tester) async {
    await setUpBlocs(tester);
    final previous = bloc.services;
    addTearDown(() => bloc.services = previous);
    final checker = _ScriptedServices();
    bloc.services = ServiceMonitor(proxy: () => null, checker: checker);
    await pumpShell(tester, const Size(1100, 1000));
    await settle(tester);
    expect(find.text('Checking services…'), findsOneWidget, reason: 'nothing checked yet');

    // Opening the section checks the services.
    await tester.tap(find.text('Site leaks').first);
    await settle(tester);
    expect(checker.calls, 3);
    expect(find.text('WELL-KNOWN SERVICES'), findsOneWidget);
    expect(find.text('2 of 3 available'), findsOneWidget);
    expect(find.text('Seen from Iran'), findsOneWidget);
    expect(find.text('MONITORED SITES'), findsOneWidget);
    expect(tester.getRect(find.text('WELL-KNOWN SERVICES')).top,
        lessThan(tester.getRect(find.text('MONITORED SITES')).top));
    await _shot(tester, 'leaks_desktop');

    await tester.tap(find.text('Check now'));
    await settle(tester);
    expect(checker.calls, 6, reason: '"Check now" doesn\'t wait for the interval');

    // The Overview tile counts the services and names the one that's blocked.
    await tester.tap(find.byTooltip('Back to Overview'));
    await settle(tester);
    expect(find.text('/ 3 OK'), findsOneWidget);
    expect(find.text('ChatGPT blocked · review'), findsOneWidget);

    // Phone: the screen's pill counts them too. (The same const AppShell
    // wouldn't rebuild into the phone shell, so unmount the desktop one.)
    await tester.pumpWidget(const SizedBox());
    AppShell.mobileOverride = true;
    addTearDown(() => AppShell.mobileOverride = null);
    await pumpShell(tester, const Size(390, 844));
    await settle(tester);
    await tester.tap(find.text('Site leaks').first);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }
    await settle(tester);
    expect(find.text('2 / 3 OK'), findsOneWidget);
    await _shot(tester, 'leaks_phone');
    await tearDownBlocs(tester);
  });

  testWidgets('every desktop section has a back button that returns to Overview', (tester) async {
    await setUpBlocs(tester);
    await pumpShell(tester, const Size(1100, 1000));
    final back = find.byTooltip('Back to Overview');
    for (final section in ['VPN', 'Site leaks', 'Connection', 'Kerio control', 'Speed test',
      'Network quality', 'Call quality', 'Data usage', 'Settings', 'Contact']) {
      expect(back, findsNothing);
      await tester.tap(find.text(section).first);
      await settle(tester);
      expect(back, findsOneWidget, reason: section);
      await tester.tap(back);
      await settle(tester);
      expect(find.byType(OverviewSection), findsOneWidget, reason: section);
    }
    await tearDownBlocs(tester);
  });

  testWidgets('Settings: desktop rows on every desktop; the leak check interval is picked', (tester) async {
    await setUpBlocs(tester);
    addTearDown(() => bloc.setLeakCheckInterval(AppSharedPreferences.defaultLeakCheckInterval));
    await pumpShell(tester, const Size(1100, 1600));
    await tester.tap(find.text('Settings').first);
    await settle(tester);

    // The test runs on a desktop: the tray flag and Launch on startup are
    // offered there, without a "Windows only" note.
    expect(find.text('Show country flag on tray icon'), findsOneWidget);
    expect(find.text('Launch on startup'), findsOneWidget);
    expect(find.text('Start IRNet automatically when you log in'), findsOneWidget);
    expect(find.textContaining('ONLY'), findsNothing);
    expect(find.text('WINDOWS & LINUX'), findsNothing);

    final pills = find.byWidgetPredicate((w) => w is SegmentedPills<int> && w.values.length == 4);
    expect(tester.widget<SegmentedPills<int>>(pills).selected, 20);
    await _shot(tester, 'settings_desktop');
    await tester.tap(find.descendant(of: pills, matching: find.text('10s')));
    await settle(tester);
    expect(tester.widget<SegmentedPills<int>>(pills).selected, 10);
    expect(await tester.runAsync(() => AppSharedPreferences.leakCheckInterval), 10);

    await tester.tap(find.text('Site leaks').first);
    await settle(tester);
    expect(find.text('Re-checked automatically every 10s'), findsOneWidget);
    await tearDownBlocs(tester);
  });

  testWidgets('desktop sidebar opens Contact, whose links open; a short window scrolls the sidebar', (tester) async {
    await setUpBlocs(tester);
    final opened = <Uri>[];
    ContactSection.opener = (uri) async {
      opened.add(uri);
      return true;
    };
    addTearDown(() => ContactSection.opener = openExternally);
    await pumpShell(tester, const Size(1100, 1000));
    expect(find.byType(ContactSummaryCard), findsNothing, reason: 'the sidebar has it on desktop');
    await tester.tap(find.text('Contact').first);
    await settle(tester);
    expect(find.byType(ContactSection), findsOneWidget);
    await _shot(tester, 'contact_desktop');
    for (final row in ['Email', 'Telegram', 'GitHub']) {
      await tester.tap(find.text(row));
      await tester.pump();
    }
    expect(opened.map((u) => u.toString()), [
      startsWith('mailto:m.javaherisaber@gmail.com'),
      'https://t.me/mehdi_javaherisaber',
      'https://github.com/javaherisaber/ir_net',
    ]);

    // Too short for every item: the list scrolls; Refresh and Exit stay put.
    await pumpShell(tester, const Size(1100, 560));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Exit').hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('Contact').first);
    await tester.pump();
    expect(find.text('Exit').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Contact').first);
    await settle(tester);
    expect(find.byType(ContactSection), findsOneWidget);
    await tearDownBlocs(tester);
  });

  testWidgets('desktop mouse buttons and driver shortcuts share section history', (tester) async {
    await setUpBlocs(tester);
    await pumpShell(tester, const Size(1100, 1000));
    Future<void> mouse(int buttons) async {
      await tester.tapAt(const Offset(700, 32), kind: PointerDeviceKind.mouse, buttons: buttons);
      await settle(tester);
    }
    Future<void> shortcut(LogicalKeyboardKey modifier, LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await settle(tester);
    }
    Future<void> native(String method) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage('ir_net/desktop_navigation',
          const StandardMethodCodec().encodeMethodCall(MethodCall(method)), (_) {});
      await settle(tester);
    }

    await mouse(kBackMouseButton);
    expect(find.byType(OverviewSection), findsOneWidget);
    await tester.tap(find.text('CONNECTED FROM'));
    await settle(tester);
    await tester.tap(find.text('Data usage').first);
    await settle(tester);
    await tester.tap(find.text('Data usage').first); // Reselecting a section does not add a visit.
    await mouse(kBackMouseButton);
    expect(find.byType(ConnectionSection), findsOneWidget);
    await mouse(kForwardMouseButton);
    expect(find.byType(UsageSection), findsOneWidget);
    await tester.tap(find.byTooltip('Back to Overview'));
    await settle(tester);
    expect(find.byType(OverviewSection), findsOneWidget);
    await native('forward');
    expect(find.byType(ConnectionSection), findsOneWidget);
    await shortcut(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.bracketRight);
    expect(find.byType(UsageSection), findsOneWidget);
    await native('back');
    expect(find.byType(ConnectionSection), findsOneWidget);
    await tester.tap(find.text('Site leaks').first);
    await settle(tester);
    await mouse(kForwardMouseButton); // Going elsewhere cleared the old forward path.
    expect(find.byType(LeakSection), findsOneWidget);
    await tester.tap(find.byType(TextField));
    await shortcut(LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowLeft);
    expect(find.byType(LeakSection), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.browserBack, platform: 'windows');
    await settle(tester);
    expect(find.byType(ConnectionSection), findsOneWidget);

    final nav = Navigator.of(tester.element(find.byType(ConnectionSection)));
    showDialog<void>(
      context: tester.element(find.byType(ConnectionSection)),
      builder: (_) => const AlertDialog(content: Text('Dialog open')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await native('back');
    await mouse(kBackMouseButton);
    expect(find.text('Dialog open'), findsOneWidget);
    nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ConnectionSection), findsOneWidget);
    await tearDownBlocs(tester);
  });

  testWidgets('clicking a sidebar item takes the gray focus highlight off one the keyboard focused', (tester) async {
    await setUpBlocs(tester);
    await pumpShell(tester, const Size(1100, 1000));
    // A click takes focus off a focused item right after it (a zero timer).
    Future<void> clickAt(Finder target) async {
      await tester.tap(target, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 1));
      await settle(tester);
    }
    Future<void> click(String item) => clickAt(find.text(item).first);
    // The sidebar item's own focus node (its InkWell's).
    FocusNode item(String title) => Focus.of(tester.element(find.text(title).first));

    await click('Data usage');
    // Arrow keys and Tab move keyboard focus, onto sidebar items too.
    item('Data usage').requestFocus();
    await tester.pump();
    expect(FocusManager.instance.highlightMode, FocusHighlightMode.traditional, reason: 'focus shows after mouse use');
    expect(item('Data usage').hasPrimaryFocus, isTrue);

    await click('Overview');
    expect(find.byType(OverviewSection), findsOneWidget);
    expect(item('Data usage').hasFocus, isFalse, reason: 'Data usage kept its gray focus highlight');
    expect(item('Overview').hasFocus, isFalse);
    // The shell still has focus, so its shortcuts work.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await settle(tester);
    expect(find.byType(UsageSection), findsOneWidget);

    // From the keyboard, Enter opens the focused item and focus stays on it.
    item('VPN').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.byType(VpnSection), findsOneWidget);
    expect(item('VPN').hasPrimaryFocus, isTrue);

    // A text field keeps its focus when clicked again (to move the caret).
    await click('Site leaks');
    await clickAt(find.byType(TextField));
    final field = FocusManager.instance.primaryFocus;
    expect(field?.context?.findAncestorStateOfType<EditableTextState>(), isNotNull);
    await clickAt(find.byType(TextField));
    expect(field!.hasPrimaryFocus, isTrue);
    await tearDownBlocs(tester);
  });

  testWidgets('the startup window fits the whole Overview, without a wide gap under it', (tester) async {
    await setUpBlocs(tester);
    // What the first window shows (the title bar, where there is one, is
    // added on top of this).
    await pumpShell(tester, initialWindowSize);
    await settle(tester);
    final scroll = find.ancestor(of: find.byType(OverviewSection), matching: find.byType(Scrollable)).first;
    expect(tester.state<ScrollableState>(scroll).position.maxScrollExtent, 0, reason: 'nothing to scroll');
    final speedBottom = tester.getRect(find.byType(SpeedSummaryCard)).bottom;
    // Still fits with the page's 20 pt bottom padding and 20 pt for what the
    // live app adds (the ping's server under the speed tile)...
    expect(speedBottom + 20 + 20, lessThanOrEqualTo(initialWindowSize.height));
    // ...and leaves no wide empty band under the last tile.
    expect(initialWindowSize.height - speedBottom, lessThan(50));
    await tearDownBlocs(tester);
  });

  testWidgets('Overview shows the new summary cards; narrow layouts fit', (tester) async {
    await setUpBlocs(tester);
    await pumpShell(tester, const Size(1180, 1100));
    await settle(tester);
    expect(find.byType(QualitySummaryCard), findsOneWidget);
    expect(find.textContaining('Top app: Google Chrome'), findsOneWidget);
    await _shot(tester, 'overview_desktop');

    // The Connection shield is a line of the "Connected from" tile, not a
    // card of its own.
    final hero = find.byType(ConnectionHeroCard);
    expect(find.descendant(of: hero, matching: find.byType(ShieldStatusLine)), findsOneWidget);
    expect(find.textContaining('Connection shield', findRichText: true), findsOneWidget);

    // The whole "Connected from" tile opens the Connection section.
    await tester.tap(find.text('CONNECTED FROM'));
    await settle(tester);
    expect(find.byType(ConnectionDetails), findsOneWidget);
    await tester.tap(find.text('Overview').first);
    await settle(tester);

    // Phone-width quality section (mobile tab) and a narrow usage section.
    tester.view.physicalSize = const Size(390, 5200);
    await tester.pumpWidget(RepaintBoundary(
      key: const ValueKey('shot'),
      child: MaterialApp(
        theme: buildAppTheme(),
        debugShowCheckedModeBanner: false,
        home: const Scaffold(
          body: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: Column(children: [
              QualitySection(compact: true),
              SizedBox(height: 24),
              CallQualitySection(compact: true),
              SizedBox(height: 24),
              UsageSection(compact: true),
            ]),
          ),
        ),
      ),
    ));
    await settle(tester);
    expect(find.text('COMPARE SERVERS'), findsOneWidget);
    expect(find.byType(DeviceCheckCard), findsOneWidget);
    expect(find.byType(CallQualityCard), findsOneWidget);
    expect(find.byType(CallMonitorCard), findsOneWidget);
    await _shot(tester, 'mobile_sections');

    await tearDownBlocs(tester);
  });
}
