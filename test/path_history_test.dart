// "Where it breaks" over time: the short reason for a verdict, timing the
// verdict shown minute by minute, storing it next to the quality history and
// reading it back per chart bucket.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/app_database.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/data/path_history.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/quality_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A hop's last minute: [received] of [sent] answered.
HopReport hop(HopHealth health, {double? rtt, double loss = 0, double? jitter, int sent = 30}) => HopReport(health,
    rtt: rtt, loss: loss, jitter: jitter, sent: sent, received: (sent * (1 - loss / 100)).round());

PathCheck check({required HopReport router, required HopReport abroad, HopReport? vpn}) => checkPath(
      hasLink: true,
      router: router,
      abroad: abroad,
      iran: const HopReport(HopHealth.ok, rtt: 12, loss: 0, sent: 3, received: 3),
      vpn: vpn,
      routerAddress: '192.168.1.1',
    );

final fineRouter = hop(HopHealth.ok, rtt: 4, jitter: 1);
final fineLine = hop(HopHealth.ok, rtt: 90, jitter: 5);

DateTime at(int minute, [int second = 0]) => DateTime.utc(2026, 12, 4, 10, minute, second);
int ts(int minute) => at(minute).millisecondsSinceEpoch ~/ 1000;

PathMinute verdict(int start, PathProblem problem, double seconds, {PathHop? blame, String reason = ''}) =>
    PathMinute(start: start, problem: problem, blame: blame, seconds: seconds, reason: reason);

void main() {
  group('short reasons', () {
    test('the router: the Wi-Fi to it lost pings', () {
      final c = check(
        router: hop(HopHealth.weak, rtt: 8, loss: 30, jitter: 4),
        abroad: hop(HopHealth.weak, rtt: 95, loss: 32, jitter: 9),
      );
      expect(c.diagnosis.problem, PathProblem.localWeak);
      expect(c.diagnosis.blame, PathHop.router);
      expect(pathReason(c, local: 'Wi-Fi'), 'the Wi-Fi to the router lost 30% of pings');
      expect(pathReason(c), 'the local network to the router lost 30% of pings');
    });

    test('the router: slow when that is what weakens the line', () {
      final c = check(
        router: hop(HopHealth.weak, rtt: 180, jitter: 12),
        abroad: hop(HopHealth.weak, rtt: 300, jitter: 20),
      );
      expect(c.diagnosis.blame, PathHop.router);
      expect(pathReason(c, local: 'LAN'), 'the LAN to the router was slow: 180 ms a ping');
    });

    test('the line: its own numbers', () {
      final c = check(router: fineRouter, abroad: hop(HopHealth.weak, rtt: 110, loss: 8, jitter: 9));
      expect(c.diagnosis.problem, PathProblem.lineWeak);
      expect(pathReason(c), 'the line abroad lost 8.0% of packets');

      final jittery = check(router: fineRouter, abroad: hop(HopHealth.weak, rtt: 120, jitter: 70));
      expect(pathReason(jittery), 'the line abroad was unsteady: 70 ms jitter');
    });

    test('the line under a VPN that adds little', () {
      final c = check(
        router: fineRouter,
        abroad: hop(HopHealth.ok, rtt: 90, loss: 2.5, jitter: 5, sent: 40),
        vpn: hop(HopHealth.weak, rtt: 120, loss: 4, jitter: 8, sent: 50),
      );
      expect(c.diagnosis.problem, PathProblem.lineWeak);
      expect(c.diagnosis.blame, PathHop.line);
      expect(pathReason(c), 'the line lost 2.5% of packets; the VPN added only 1.5% (4.0% through it)');
    });

    test('the VPN: what it adds on top of a fine line', () {
      final c = check(router: fineRouter, abroad: fineLine, vpn: hop(HopHealth.weak, rtt: 420, jitter: 12));
      expect(c.diagnosis.problem, PathProblem.vpnWeak);
      expect(pathReason(c), 'the VPN added 330 ms on top of the line (420 ms through it)');

      final lossy = check(router: fineRouter, abroad: fineLine, vpn: hop(HopHealth.weak, rtt: 140, loss: 20, jitter: 9));
      expect(pathReason(lossy), 'the VPN lost 20% more packets than the line (20% through it)');
    });

    test('outages and fine checks', () {
      final vpnDown = check(router: fineRouter, abroad: fineLine, vpn: hop(HopHealth.down, loss: 100));
      expect(vpnDown.diagnosis.problem, PathProblem.vpn);
      expect(pathReason(vpnDown), 'nothing got through the VPN while the line worked (90 ms abroad)');

      final lineDown = checkPath(
        hasLink: true,
        router: fineRouter,
        abroad: hop(HopHealth.down, loss: 100),
        iran: const HopReport(HopHealth.down, loss: 100, sent: 3),
      );
      expect(lineDown.diagnosis.blame, PathHop.line);
      expect(pathReason(lineDown), 'the router answered, but nothing got past it');

      final fine = check(router: fineRouter, abroad: fineLine, vpn: hop(HopHealth.ok, rtt: 140, jitter: 9));
      expect(pathReason(fine), 'router, line and VPN looked fine');
      final noRouter = check(router: HopReport.absent, abroad: fineLine);
      expect(pathReason(noRouter), 'line looked fine');
    });
  });

  group('PathRecorder', () {
    const vpnWeak = PathMoment(PathProblem.vpnWeak, 'the VPN added 330 ms', blame: PathHop.vpn);
    const fine = PathMoment(PathProblem.fine, 'router, line and VPN looked fine');

    test('credits the verdict shown until the next one, minute by minute', () {
      final r = PathRecorder();
      r.record(at(0, 50), fine);
      r.record(at(0, 56), fine);
      r.record(at(1, 2), vpnWeak); // fine 50→62 s: 10 s in minute 0, 2 s in minute 1
      r.record(at(1, 8), vpnWeak);
      r.record(at(1, 10), null); // the check stopped
      r.record(at(1, 40), null);
      final minutes = r.takePending()..sort((a, b) => a.start.compareTo(b.start));
      expect([for (final m in minutes) (m.start, m.problem, m.seconds)], [
        (ts(0), PathProblem.fine, 10.0),
        (ts(1), PathProblem.fine, 2.0),
        (ts(1), PathProblem.vpnWeak, 8.0),
      ]);
      expect(minutes.last.blame, PathHop.vpn);
      expect(minutes.last.reason, 'the VPN added 330 ms');
      expect(r.takePending(), isEmpty, reason: 'taken once');
      expect(r.isOpen, isFalse);
    });

    test('a long gap is a stall or a sleep: only maxGap of it counts', () {
      final r = PathRecorder(maxGap: const Duration(seconds: 9));
      r.record(at(0), fine);
      r.record(at(5), fine);
      expect(r.takePending().single.seconds, 9);
    });

    test('the latest reason of a minute wins; clear forgets everything', () {
      final r = PathRecorder();
      r.record(at(0), const PathMoment(PathProblem.vpnWeak, 'added 200 ms', blame: PathHop.vpn));
      r.record(at(0, 2), const PathMoment(PathProblem.vpnWeak, 'added 260 ms', blame: PathHop.vpn));
      r.record(at(0, 4), null);
      expect(r.takePending().single.reason, 'added 260 ms');
      r.record(at(0, 6), fine);
      r.clear();
      r.record(at(0, 8), fine);
      expect(r.takePending(), isEmpty);
    });
  });

  group('PathBin', () {
    test('the hop blamed the longest explains a bucket, even if fine was shown longer', () {
      final bin = PathBin(0, [
        verdict(0, PathProblem.fine, 300),
        verdict(0, PathProblem.lineWeak, 50, blame: PathHop.line, reason: 'line'),
        verdict(0, PathProblem.localWeak, 40, blame: PathHop.router, reason: 'wifi slow'),
        verdict(0, PathProblem.local, 30, blame: PathHop.router, reason: 'router down'),
      ]);
      expect(bin.checkedSeconds, 420);
      expect(bin.secondsFor(PathHop.router), 70);
      expect(bin.lead!.reason, 'wifi slow', reason: 'router 70 s beats line 50 s; its longest verdict');
      expect(pathVerdictLabel(bin.lead), 'Router');
      expect(pathVerdictTitle(bin.lead), 'Router (Wi-Fi / LAN)');
    });

    test('with nothing to blame, the verdict shown the longest; none: not checked', () {
      final fine = PathBin(0, [
        verdict(0, PathProblem.fine, 50, reason: 'router and line looked fine'),
        verdict(0, PathProblem.cantBypass, 10),
      ]);
      expect(pathVerdictLabel(fine.lead), 'None');
      expect(pathVerdictTitle(fine.lead), 'No weak hop found');
      expect(pathVerdictLabel(PathBin(0, [verdict(0, PathProblem.cantBypass, 10)]).lead), 'Can\'t tell');
      expect(pathVerdictLabel(null), 'Not checked');
    });
  });

  group('QualityStore path history', () {
    late Database db;
    late QualityStore store;

    setUpAll(sqfliteFfiInit);
    setUp(() async {
      db = await AppDatabase.openAt(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
      store = QualityStore(db);
    });
    tearDown(() => db.close());

    QualityWindow window(int ts, String server) => QualityWindow(ts, server)
      ..ticks = 30
      ..seconds = 60;

    test('adds what was credited, and reads it back per bucket with the latest reason', () async {
      await store.savePathMinutes([
        verdict(ts(0), PathProblem.vpnWeak, 20, blame: PathHop.vpn, reason: 'first'),
        verdict(ts(0), PathProblem.fine, 25),
      ]);
      await store.savePathMinutes([
        verdict(ts(0), PathProblem.vpnWeak, 10, blame: PathHop.vpn, reason: 'second'),
        verdict(ts(3), PathProblem.vpnWeak, 60, blame: PathHop.vpn, reason: 'third'),
        verdict(ts(7), PathProblem.localWeak, 45, blame: PathHop.router, reason: 'wifi'),
      ]);
      final minutes = await store.pathMinutes(from: ts(0), to: ts(10));
      expect([for (final m in minutes) (m.start, m.problem, m.seconds, m.reason)], [
        (ts(0), PathProblem.vpnWeak, 30.0, 'second'),
        (ts(0), PathProblem.fine, 25.0, ''),
        (ts(3), PathProblem.vpnWeak, 60.0, 'third'),
        (ts(7), PathProblem.localWeak, 45.0, 'wifi'),
      ]);

      final bins = await store.pathHistory(from: ts(0), to: ts(10), binSeconds: 300);
      expect(bins.keys, [ts(0), ts(5)]);
      final first = bins[ts(0)]!;
      expect(first.checkedSeconds, 115);
      expect(first.secondsFor(PathHop.vpn), 90);
      expect(first.lead!.reason, 'third', reason: 'the latest minute\'s reason');
      expect(first.lead!.blame, PathHop.vpn);
      expect(bins[ts(5)]!.lead!.blame, PathHop.router);
      expect(await store.pathHistory(from: ts(10), to: ts(20), binSeconds: 300), isEmpty, reason: 'not checked');
    });

    test('a selected server keeps the minutes it was measured in', () async {
      await store.saveWindows([window(ts(0), 'a'), window(ts(1), 'b')]);
      await store.savePathMinutes([
        verdict(ts(0), PathProblem.lineWeak, 60, blame: PathHop.line),
        verdict(ts(1), PathProblem.vpnWeak, 60, blame: PathHop.vpn),
      ]);
      final onA = await store.pathHistory(from: ts(0), to: ts(5), binSeconds: 300, servers: ['a']);
      expect(onA[ts(0)]!.lead!.blame, PathHop.line);
      expect(onA[ts(0)]!.checkedSeconds, 60);
    });

    test('old verdicts are pruned and cleared with the history', () async {
      final now = DateTime.now();
      final old = now.subtract(QualityStore.retention + const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000;
      final recent = now.millisecondsSinceEpoch ~/ 1000 - 120;
      await store.savePathMinutes([
        verdict(old - old % 60, PathProblem.fine, 60),
        verdict(recent - recent % 60, PathProblem.fine, 60),
      ]);
      await store.prune(now);
      expect(await store.pathMinutes(from: 0, to: recent + 60), hasLength(1));
      await store.clear();
      expect(await store.pathMinutes(from: 0, to: recent + 60), isEmpty);
    });

    test('a verdict this version doesn\'t know is skipped', () async {
      await db.insert('path_minute', {'ts': ts(0), 'problem': 'fromTheFuture', 'secs': 30, 'reason': ''});
      expect(await store.pathMinutes(from: ts(0), to: ts(1)), isEmpty);
      expect(await store.pathHistory(from: ts(0), to: ts(1), binSeconds: 60), isEmpty);
    });
  });

  test('a version 2 database gets the verdict table, and keeps its history', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('irnet_db');
    final path = '${dir.path}/irnet.db';
    final v2 = await databaseFactoryFfiNoIsolate.openDatabase(path,
        options: OpenDatabaseOptions(
          version: 2,
          onCreate: (db, _) async {
            for (final statement in AppDatabase.schema.where((s) => !s.contains('path_minute'))) {
              await db.execute(statement);
            }
            await db.insert('quality_minute', {'ts': 60, 'server': 'a', 'ticks': 30, 'secs': 60});
          },
        ));
    await v2.close();
    final v3 = await AppDatabase.openAt(path, factory: databaseFactoryFfiNoIsolate);
    expect(await v3.getVersion(), 3);
    expect((await v3.rawQuery('SELECT ticks FROM quality_minute')).single['ticks'], 30);
    final store = QualityStore(v3);
    await store.savePathMinutes([verdict(60, PathProblem.fine, 12)]);
    expect((await store.pathMinutes(from: 0, to: 120)).single.seconds, 12);
    await v3.close();
    await dir.delete(recursive: true);
  });

  test('a database an older version set back to version 2 opens again, and keeps its history', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('irnet_db');
    final path = '${dir.path}/irnet.db';
    final v3 = await AppDatabase.openAt(path, factory: databaseFactoryFfiNoIsolate);
    await QualityStore(v3).savePathMinutes([verdict(60, PathProblem.fine, 12)]);
    await v3.close();
    // IRNet 2.2.1 and older: schema version 2, no onDowngrade.
    final v2 = await databaseFactoryFfiNoIsolate.openDatabase(path, options: OpenDatabaseOptions(version: 2));
    expect(await v2.getVersion(), 2);
    await v2.close();
    final again = await AppDatabase.openAt(path, factory: databaseFactoryFfiNoIsolate);
    expect(await again.getVersion(), 3);
    expect((await QualityStore(again).pathMinutes(from: 0, to: 120)).single.seconds, 12);
    await again.close();
    await dir.delete(recursive: true);
  });
}
