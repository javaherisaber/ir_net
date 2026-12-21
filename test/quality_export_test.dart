// The network-quality export: the report snapshot taken from the controller,
// its findings, the text summary, the CSV/ZIP files and the PDF report.
//
// Set IRNET_REPORTS=/some/dir to also keep the generated PDF and ZIP:
//   IRNET_REPORTS=/tmp/reports flutter test test/quality_export_test.dart

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/app_database.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/data/path_history.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/quality_report.dart';
import 'package:ir_net/data/quality_store.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/ui/quality_widgets.dart';
import 'package:ir_net/utils/file_delivery.dart';
import 'package:ir_net/utils/quality_export.dart';
import 'package:ir_net/utils/quality_monitor.dart';
import 'package:ir_net/utils/quality_report_pdf.dart';
import 'package:ir_net/utils/time_utils.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/quality_seed.dart';

const amsterdam = {
  'query': '172.233.41.190',
  'country': 'The Netherlands',
  'countryCode': 'NL',
  'regionName': 'North Holland',
  'city': 'Amsterdam',
  'isp': 'Akamai Technologies, Inc.',
};

/// Pages in a PDF: page objects are plain dictionaries even when content
/// streams are compressed.
int pageCount(Uint8List pdf) => RegExp(r'/Type\s*/Page[^s]').allMatches(latin1.decode(pdf)).length;

Future<void> keep(String name, List<int> bytes) async {
  final dir = Platform.environment['IRNET_REPORTS'];
  if (dir == null) return;
  await Directory(dir).create(recursive: true);
  await File('$dir/$name').writeAsBytes(bytes);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  late ReportFonts fonts;

  setUpAll(() async {
    sqfliteFfiInit();
    fonts = await ReportFonts.load((path) async => ByteData.sublistView(await File(path).readAsBytes()));
  });

  setUp(() async {
    AppSharedPreferences.resetCache();
    SharedPreferences.setMockInitialValues({'flutter.qualityMonitoring': false});
    db = await AppDatabase.openAt(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
  });
  tearDown(() => db.close());

  /// A controller over the seeded day, connected through Amsterdam, with a
  /// minute of live probes in memory.
  Future<QualityBloc> seeded({bool seed = true}) async {
    if (seed) await seedQuality(QualityStore(db), DateTime.now());
    var clock = DateTime.now().subtract(const Duration(seconds: 60));
    final monitor = QualityMonitor(
      udp: ScriptedProber((i) => i % 11 == 4 ? null : 96 + (i * 7 % 13)),
      http: ScriptedProber((i) => 121),
      clock: () => clock,
    );
    final quality = QualityBloc(monitor: monitor, database: () async => db, callTester: InstantCallTester());
    await quality.initialize();
    quality.onIpLookup(amsterdam);
    for (var i = 0; i < 30; i++) {
      await monitor.runTick();
      clock = clock.add(const Duration(seconds: 2));
    }
    return quality;
  }

  group('report snapshot', () {
    test('follows the dashboard range, grouping and selection', () async {
      final quality = await seeded();
      final report = (await quality.report(appVersion: '1.5.0', platform: 'macOS'))!;
      expect(report.range, QualityRange.hours24);
      expect(report.rows.map((r) => r.key), containsAll(['185.220.101.0/24', '45.86.200.0/24', '172.233.41.0/24']));
      expect(report.selected, isNull);
      expect(report.current?.ip, '172.233.41.190');
      expect(report.minutes.length, greaterThan(24 * 60 - 10));
      expect(report.callTests, hasLength(2));
      expect(report.samples, isNotEmpty, reason: 'live probes for probes.csv');
      expect(report.probeInterval, const Duration(seconds: 2));
      expect(reportScope(report), 'All servers, compared by subnet');

      quality.toggleSelected('185.220.101.0/24');
      final selected = (await quality.report())!;
      expect(selected.selected?.key, '185.220.101.0/24');
      expect(selected.scopeMinutes.every((m) => m.server == '185.220.101.12'), isTrue);
      expect(selected.minutes.length, report.minutes.length, reason: 'raw data keeps every server');
      expect(reportScope(selected), 'Hetzner DE #2 (185.220.101.12)');
      expect(selected.total.ticks, lessThan(report.total.ticks));

      quality.toggleSelected('185.220.101.0/24');
      quality.setRange(QualityRange.hours6);
      final sixHours = (await quality.report())!;
      expect(sixHours.rows.map((r) => r.key), ['172.233.41.0/24'], reason: 'only Amsterdam in the last 6 h');
      expect(sixHours.callTests, isEmpty);
      await quality.dispose();
    });

    test('outages, lossy minutes and weakest periods', () async {
      final quality = await seeded();
      final report = (await quality.report())!;
      // Istanbul's phase drops out for 4 minutes three times.
      expect(report.outages, hasLength(3));
      for (final o in report.outages) {
        expect(o.end - o.start, 3 * 60);
        expect(o.downSeconds, closeTo(4 * 30 * 2, 0.1));
      }
      expect(report.lossyMinutes(), greaterThan(0));
      final worst = report.worstPeriods();
      expect(worst, isNotEmpty);
      for (var i = 1; i < worst.length; i++) {
        expect(worst[i].stats.score!.value, greaterThanOrEqualTo(worst[i - 1].stats.score!.value));
      }
      expect(worst.every((b) => b.stats.weak), isTrue);
      expect(report.weakPeriods.take(worst.length), worst);
      expect(report.weakPeriods.length, greaterThan(worst.length), reason: 'Istanbul\'s 8 hours are weak');

      // The Network quality screen sums up the same outages.
      final dashboard = await quality.dashboard.first;
      expect([for (final o in dashboard.outages) (o.start, o.end, o.downSeconds)],
          [for (final o in report.outages) (o.start, o.end, o.downSeconds)]);
      final summary = dashboard.outageSummary;
      expect(summary.count, 3);
      expect(summary.downSeconds, closeTo(3 * 4 * 30 * 2, 0.1));
      expect(summary.longest!.downSeconds, closeTo(4 * 30 * 2, 0.1));
      expect(dashboard.mostBlamed, isNull, reason: '"Where it breaks" never ran');
      expect(QualityOutageSummary.text(dashboard), '3 outages · 12m down · longest 4m');

      // A server without outages has none on screen either.
      final calm = dashboard.rows.firstWhere((r) => r.stats.downTicks == 0);
      quality.toggleSelected(calm.key);
      await quality.reload();
      final selected = await quality.dashboard.first;
      expect(selected.filter.selected, calm.key);
      expect(selected.outages, isEmpty);
      expect(QualityOutageSummary.text(selected), 'No outages');
      await quality.dispose();
    });
  });

  group('findings and summary', () {
    test('describe the period in plain language', () async {
      final quality = await seeded();
      final report = (await quality.report(appVersion: '1.5.0', platform: 'macOS'))!;
      final findings = reportFindings(report).map((f) => f.text).toList();
      expect(findings.first, startsWith('Overall quality was '));
      expect(findings, contains(startsWith('Ping averaged ')));
      expect(findings, contains(startsWith('Packet loss averaged ')));
      expect(findings, contains(startsWith('Connectivity dropped completely 3 times, about 12m in total')));
      expect(findings, contains(startsWith('Estimated call quality: voice MOS ')));
      expect(findings, contains(startsWith('Latest call test (')));
      expect(findings, contains(matches(RegExp(r'^Best server: Hetzner DE #2 \(score \d+\); worst: Istanbul, Turkey'))));
      expect(findings, contains(startsWith('Worst period: ')));

      final summary = reportSummary(report);
      expect(summary, startsWith('IRNet network quality report\nPeriod: Last 24 hours, '));
      expect(summary, contains('Scope: All servers, compared by subnet'));
      expect(summary, contains('Current exit: 172.233.41.190 — Amsterdam, The Netherlands — Akamai Technologies, Inc.'));
      expect(summary, contains('Generated by IRNet 1.5.0 on macOS'));
      expect(summary, contains('1. Hetzner DE #2 (185.220.101.12): score '));
      expect(summary, contains('Amsterdam, The Netherlands (172.233.41.190) [current]'));
      expect(summary, contains('\nCall tests\n'));
      await quality.dispose();
    });

    test('an empty period says so', () async {
      final quality = await seeded(seed: false);
      await quality.clearHistory();
      final report = (await quality.report())!;
      expect(report.isEmpty, isTrue);
      expect(reportFindings(report).single.text, 'No quality measurements were recorded in this period.');
      expect(reportSummary(report), contains('No quality measurements in this period.'));
      final pdf = await buildQualityReportPdf(report, fonts);
      expect(latin1.decode(pdf.sublist(0, 5)), '%PDF-');
      expect(ZipDecoder().decodeBytes(buildReportZip(report)).files, hasLength(7));
      await quality.dispose();
    });

    // The same rule as on screen: no score from a handful of probes.
    test('a server seen for a few seconds is listed without a score', () async {
      final quality = await seeded();
      final store = QualityStore(db);
      final at = DateTime.now().subtract(const Duration(hours: 3));
      await store.touchServer(
          const ServerInfo(ip: '198.51.100.20', country: 'Finland', countryCode: 'FI', city: 'Helsinki'), at);
      // Three probes, one lost: 33 % loss would be the worst score of the day.
      final blip = QualityWindow(minuteStart(at), '198.51.100.20')
        ..ticks = 3
        ..seconds = 6;
      blip.udp
        ..addReply(60)
        ..addLost()
        ..addReply(62, previous: 60);
      await store.saveWindows([blip]);

      final report = (await quality.report())!;
      final row = report.rows.last;
      expect(row.info.city, 'Helsinki', reason: 'rows without a verdict come last');
      expect(row.stats.score!.value, lessThan(report.scoredRows.last.stats.score!.value));
      expect(report.scoredRows, isNot(contains(row)));

      final findings = reportFindings(report).map((f) => f.text).toList();
      expect(findings, contains(contains('worst: Istanbul, Turkey (score ')));
      final summary = reportSummary(report);
      expect(summary, contains('4. Helsinki, Finland (198.51.100.20): too little data for a score · ping 61 ms'));
      expect(summary, contains(RegExp(r'Helsinki.*voice — · video — · 6s')));

      final csv = const LineSplitter().convert(serversCsv(report));
      final header = csv.first.replaceFirst('\uFEFF', '').split(',');
      final cells = csv.firstWhere((line) => line.startsWith('"Helsinki, Finland"')).split(',');
      String cell(String column) => cells[header.indexOf(column) + 1]; // the quoted name holds a comma
      expect(cell('monitored_s'), '6');
      expect(cell('score'), isEmpty);
      expect(cell('grade'), isEmpty);
      expect(cell('voice_mos'), isEmpty);
      expect(cell('ping_ms'), '61.0', reason: 'the measurements themselves stay');
      expect(cell('udp_sent'), '3');

      final pdf = await buildQualityReportPdf(report, fonts);
      expect(latin1.decode(pdf.sublist(0, 5)), '%PDF-');
      await quality.dispose();
    });

    test('a period with only a few probes has no overall score', () async {
      final monitor = QualityMonitor(
        udp: ScriptedProber((i) => i == 1 ? null : 100),
        http: ScriptedProber((i) => 120),
      );
      final quality = QualityBloc(monitor: monitor, database: () async => db, callTester: InstantCallTester());
      await quality.initialize();
      quality.onIpLookup(amsterdam);
      for (var i = 0; i < 3; i++) {
        await monitor.runTick();
      }
      final report = (await quality.report())!;
      expect(report.total.score, isNotNull);
      expect(report.total.verdict, isNull);

      final findings = reportFindings(report).map((f) => f.text).toList();
      expect(findings, [
        'Too little was measured in this period for a score: a score takes 15 probes or a minute of monitoring.',
      ]);
      expect(report.worstPeriods(), isEmpty, reason: 'one lost probe of three is not a weak period');
      final summary = reportSummary(report);
      expect(summary, contains('Overall: too little data for a score (6s monitored)'));
      expect(summary, isNot(contains('Calls: voice MOS')));
      expect(summary, contains('1. Amsterdam, The Netherlands (172.233.41.190) [current]: too little data for a score'));

      final pdf = await buildQualityReportPdf(report, fonts);
      expect(latin1.decode(pdf.sublist(0, 5)), '%PDF-');
      await keep('too-little-data.pdf', pdf);
      await quality.dispose();
    });
  });

  group('files', () {
    test('CSV fields are quoted per RFC 4180; times carry their offset', () {
      expect(csvField(null), '');
      expect(csvField(12.5), '12.5');
      expect(csvField('plain'), 'plain');
      expect(csvField('a,b'), '"a,b"');
      expect(csvField('say "hi"'), '"say ""hi"""');
      expect(csvField('two\nlines'), '"two\nlines"');
      expect(isoLocal(1761487500), matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d([+-]\d\d:\d\d|Z)$')));
      expect(utcOffsetLabel(const Duration(hours: 3, minutes: 30)), 'UTC+03:30');
      expect(utcOffsetLabel(const Duration(hours: -5)), 'UTC-05:00');
      expect(utcOffsetLabel(Duration.zero), 'UTC');
    });

    test('the ZIP holds a README and one CSV per table', () async {
      final quality = await seeded();
      await quality.rename('185.220.101.12', 'Hetzner "DE", #2');
      final report = (await quality.report())!;
      final zip = buildReportZip(report);
      await keep(reportFileName(report, 'zip'), zip);
      final entries = ZipDecoder().decodeBytes(zip).files;
      final files = {for (final f in entries) f.name: utf8.decode(f.content)};
      expect(files.keys,
          ['README.txt', 'servers.csv', 'history.csv', 'minutes.csv', 'path.csv', 'call_tests.csv', 'probes.csv']);
      expect(files['README.txt'], startsWith('IRNet network quality report'));
      expect(files['README.txt'], contains('minutes.csv'));
      expect(files['README.txt'], contains('path.csv'));
      List<String> lines(String name) => files[name]!.split('\r\n')..removeLast();
      for (final f in entries.where((f) => f.name.endsWith('.csv'))) {
        expect(f.content.sublist(0, 3), [0xEF, 0xBB, 0xBF], reason: '${f.name}: BOM so Excel reads UTF-8');
      }
      expect(lines('minutes.csv'), hasLength(report.minutes.length + 1));
      expect(lines('history.csv'), hasLength(report.bins.length + 1));
      expect(lines('call_tests.csv'), hasLength(3));
      expect(lines('probes.csv'), hasLength(report.samples.length + 1));
      expect(lines('path.csv').single.replaceFirst('\uFEFF', ''), 'minute,verdict,blamed_hop,shown_s,reason',
          reason: 'never checked');
      final servers = lines('servers.csv');
      expect(servers.first, startsWith('name,label,ips,country'));
      expect(servers, contains(startsWith('"Hetzner ""DE"", #2","Hetzner ""DE"", #2",185.220.101.12,Germany,DE,')));
      expect(servers.where((l) => l.contains(',yes,')), hasLength(1), reason: 'one current server');
      expect(reportFileName(report, 'zip'), matches(RegExp(r'^IRNet-network-quality-\d{4}-\d\d-\d\d-\d{4}\.zip$')));
      await quality.dispose();
    });

    test('each weak period says which hop was to blame, or that it wasn\'t checked', () async {
      final quality = await seeded();
      final store = QualityStore(db);
      final before = (await quality.report())!;
      expect(before.pathBins, isEmpty);
      expect(before.blameOf(before.worstPeriods().first), isNull);
      expect(reportFindings(before).map((f) => f.text), contains(endsWith('Where it broke: not checked.')));

      // "Where it breaks" was open during the worst period (the router lost
      // pings) and during another weak one (the line was slow).
      final worst = before.worstPeriods().first;
      final other = before.weakPeriods.last;
      await store.savePathMinutes([
        for (var m = 0; m < 3; m++)
          PathMinute(
              start: worst.start + m * 60,
              problem: PathProblem.localWeak,
              blame: PathHop.router,
              seconds: 60,
              reason: 'the Wi-Fi to the router lost ${30 + m}% of pings'),
        PathMinute(start: worst.start + 180, problem: PathProblem.fine, seconds: 30, reason: 'router and line looked fine'),
        PathMinute(
            start: other.start,
            problem: PathProblem.lineWeak,
            blame: PathHop.line,
            seconds: 45,
            reason: 'the line abroad was slow: 310 ms'),
      ]);
      final report = (await quality.report(appVersion: '2.3.0', platform: 'macOS'))!;
      expect(report.pathMinutes, hasLength(5));
      final lead = report.blameOf(report.worstPeriods().first)!;
      expect(lead.blame, PathHop.router);
      expect(lead.reason, 'the Wi-Fi to the router lost 32% of pings', reason: 'the latest minute\'s');
      expect(report.blameOf(report.weakPeriods.last)!.blame, PathHop.line);

      final findings = reportFindings(report).map((f) => f.text).toList();
      expect(findings, contains(endsWith('Where it broke: Router (Wi-Fi / LAN); the Wi-Fi to the router lost 32% of pings.')));
      final n = report.weakPeriods.length;
      expect(weakPeriodBlame(report), {'Router': 1, 'Line': 1, 'Not checked': n - 2});
      final dashboard = await quality.dashboard.first;
      expect(blameCounts(weakBinsOf(dashboard.bins), dashboard.pathBins), weakPeriodBlame(report));
      expect(dashboard.mostBlamed, PathHop.router, reason: 'a tie goes to the nearer hop');
      expect(QualityOutageSummary.text(dashboard), endsWith(' · most often broke at Router (Wi-Fi / LAN)'));
      expect(findings, contains(startsWith('Where the $n weak periods broke: Router 1, Line 1, Not checked ${n - 2} '
          '(some weren\'t checked: the “Where it breaks” check runs only while its card is on screen')));
      expect(reportSummary(report), contains('Where it broke: Router (Wi-Fi / LAN)'));

      final history = const LineSplitter().convert(historyCsv(report));
      final header = history.first.replaceFirst('\uFEFF', '').split(',');
      expect(header.sublist(header.length - 4), ['weak', 'where_it_broke', 'where_it_broke_reason', 'path_checked_s']);
      final row = history.firstWhere((l) => l.startsWith(isoLocal(worst.start))).split(',');
      expect(row.sublist(row.length - 4), ['yes', 'Router', 'the Wi-Fi to the router lost 32% of pings', '210']);
      final unchecked = history.lastWhere((l) => l.contains(',yes,Not checked,'));
      expect(unchecked, endsWith(',yes,Not checked,,0'));
      final path = const LineSplitter().convert(pathCsv(report));
      expect(path, hasLength(6));
      expect(path, contains('${isoLocal(worst.start)},localWeak,Router,60.0,the Wi-Fi to the router lost 30% of pings'));
      expect(path, contains('${isoLocal(other.start)},lineWeak,Line,45.0,the line abroad was slow: 310 ms'));

      final pdf = await buildQualityReportPdf(report, fonts);
      await keep('weak-periods-${reportFileName(report, 'pdf')}', pdf);
      expect(latin1.decode(pdf.sublist(0, 5)), '%PDF-');
      expect(pageCount(pdf), inInclusiveRange(2, 4));
      await quality.dispose();
    });

    test('the PDF report renders every section on A4 pages', () async {
      final quality = await seeded();
      quality.onIpLookup(amsterdam);
      final report = (await quality.report(appVersion: '1.5.0', platform: 'macOS'))!;
      final watch = Stopwatch()..start();
      final pdf = await buildQualityReportPdf(report, fonts);
      watch.stop();
      await keep(reportFileName(report, 'pdf'), pdf);
      expect(latin1.decode(pdf.sublist(0, 5)), '%PDF-');
      expect(pageCount(pdf), inInclusiveRange(2, 4));
      expect(latin1.decode(pdf), matches(RegExp(r'/MediaBox\s*\[\s*0 0 595\.2\d* 841\.8\d*\s*\]')), reason: 'A4');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      await quality.dispose();
    });

    test('a VPN rotating through the IPs of one subnet is one server everywhere', () async {
      final quality = await seeded();
      await seedRotatingVpn(QualityStore(db), DateTime.now());
      final report = (await quality.report(appVersion: '1.6.0', platform: 'Windows'))!;
      final rows = {for (final r in report.rows) r.key: r};
      expect(rows.keys, unorderedEquals(
          ['185.220.101.0/24', '45.86.200.0/24', '172.233.41.0/24', '205.252.135.0/24', '94.20.158.0/24', '94.20.159.0/24']));
      final pccw = rows['205.252.135.0/24']!;
      expect(pccw.ips, hasLength(rotatingVpnIps));
      expect(pccw.monitored, const Duration(seconds: rotatingVpnIps * 40));

      // Rows with the same place are told apart where there is no IP column.
      expect(report.nameOf(pccw), 'Frankfurt am Main, Germany');
      expect(report.nameOf(rows['94.20.158.0/24']!), 'Baku, Azerbaijan · 94.20.158.0/24');
      final findings = reportFindings(report).map((f) => f.text);
      expect(findings, contains(contains('worst: Baku, Azerbaijan · 94.20.159.0/24 (score ')));

      final summary = reportSummary(report);
      expect(summary, contains('. Frankfurt am Main, Germany (205.252.135.0/24 · 40 IPs): score '));
      expect(summary, contains('. Baku, Azerbaijan (94.20.159.0/24 · 2 IPs): score '));

      final files = {
        for (final f in ZipDecoder().decodeBytes(buildReportZip(report)).files) f.name: utf8.decode(f.content),
      };
      final servers = files['servers.csv']!.split('\r\n');
      final pccwLines = servers.where((l) => l.contains('205.252.135.'));
      expect(pccwLines, hasLength(1), reason: 'one row for the whole subnet');
      expect(pccwLines.single, startsWith('"Frankfurt am Main, Germany",,205.252.135.'));
      expect('205.252.135.'.allMatches(pccwLines.single), hasLength(rotatingVpnIps), reason: 'every IP listed');
      expect(files['minutes.csv'], contains(',205.252.135.205,'), reason: 'raw minutes keep each IP');

      quality.toggleSelected('205.252.135.0/24');
      final selected = (await quality.report())!;
      expect(reportScope(selected), 'Frankfurt am Main, Germany (205.252.135.0/24 · 40 IPs)');
      expect(selected.scopeMinutes, hasLength(rotatingVpnIps));

      final pdf = await buildQualityReportPdf(report, fonts);
      await keep('rotating-vpn-${reportFileName(report, 'pdf')}', pdf);
      expect(pageCount(pdf), inInclusiveRange(2, 4));
      await quality.dispose();
    });

    test('labels the fonts cannot draw fall back to the location', () async {
      final quality = await seeded();
      await quality.rename('172.233.41.190', 'سرور هلند');
      final report = (await quality.report())!;
      expect(fonts.canWrite('Hetzner DE #2'), isTrue);
      expect(fonts.canWrite('سرور هلند'), isFalse);
      expect(fonts.clean('Zürich → İstanbul'), 'Zürich → İstanbul');
      expect(fonts.clean('VPN سرور'), 'VPN ????');

      final printable = report.keepingLabels(fonts.canWrite);
      ServerQuality row(QualityReport r, String key) => r.rows.firstWhere((q) => q.key == key);
      expect(report.titleOf(row(report, '172.233.41.0/24')), 'سرور هلند');
      expect(printable.titleOf(row(printable, '172.233.41.0/24')), 'Amsterdam, The Netherlands');
      expect(printable.titleOf(row(printable, '185.220.101.0/24')), 'Hetzner DE #2');
      expect(printable.current?.label, isNull);
      expect(printable.serverName('172.233.41.190'), 'Amsterdam, The Netherlands');
      expect(pageCount(await buildQualityReportPdf(report, fonts)), greaterThanOrEqualTo(2));
      await quality.dispose();
    });

    test('saved files never overwrite an earlier export', () async {
      final dir = await Directory.systemTemp.createTemp('irnet_export');
      addTearDown(() => dir.delete(recursive: true));
      expect(FileDelivery.uniqueFile(dir, 'report.pdf').path, p.join(dir.path, 'report.pdf'));
      File(p.join(dir.path, 'report.pdf')).writeAsStringSync('1');
      File(p.join(dir.path, 'report (2).pdf')).writeAsStringSync('2');
      expect(FileDelivery.uniqueFile(dir, 'report.pdf').path, p.join(dir.path, 'report (3).pdf'));
    });
  });
}
