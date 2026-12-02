// The Android collector against a mocked `ir_net/net_usage` channel, and the
// usage bloc's "needs usage access" flow.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/app_database.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/data/usage.dart';
import 'package:ir_net/data/usage_store.dart';
import 'package:ir_net/usage_bloc.dart';
import 'package:ir_net/utils/ip_enricher.dart';
import 'package:ir_net/utils/ip_tools.dart';
import 'package:ir_net/utils/usage_collectors.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const channel = MethodChannel('ir_net/net_usage');

/// Fake NetworkStatsManager: cumulative bytes per uid, plus a daily history.
class FakeStats {
  bool access = true;
  final totals = <int, (String, int, int)>{};

  /// Names Android gives for uids when asked later ("appNames").
  final names = <int, String>{};

  /// App labels the fake has an icon for ("appIcons").
  final icons = <String>{};
  final calls = <MethodCall>[];

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'hasUsageAccess':
        return access;
      case 'openUsageAccessSettings':
        return null;
      case 'appIcons':
        // An icon for every app that is asked for by its package or a known label.
        return {
          for (final app in ((call.arguments as Map)['apps'] as List).cast<Map>())
            if (app['package'] != null || icons.contains(app['name'])) app['name']: Uint8List.fromList([1, 2, 3]),
        };
      case 'appNames':
        return {for (final uid in ((call.arguments as Map)['uids'] as List).cast<int>()) uid: names[uid] ?? 'App $uid'};
      case 'querySummary':
        if (!access) throw PlatformException(code: 'NO_ACCESS', message: 'denied');
        final args = call.arguments as Map;
        final start = DateTime.fromMillisecondsSinceEpoch(args['start'] as int);
        final end = DateTime.fromMillisecondsSinceEpoch(args['end'] as int);
        // History queries (a day or less, in the past): 1 MB per app per day,
        // spread evenly over the period.
        if (end.difference(start) <= const Duration(days: 1) && !end.isAfter(DateTime.now())) {
          final share = end.difference(start).inMinutes / const Duration(days: 1).inMinutes;
          return [
            for (final e in totals.entries)
              {
                'uid': e.key,
                'package': 'pkg.${e.key}',
                'name': e.value.$1,
                'rx': (1000000 * share).round(),
                'tx': (100000 * share).round(),
              },
          ];
        }
        return [
          for (final e in totals.entries)
            {'uid': e.key, 'package': 'pkg.${e.key}', 'name': e.value.$1, 'rx': e.value.$2, 'tx': e.value.$3},
        ];
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeStats stats;

  setUp(() {
    stats = FakeStats();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, stats.handle);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  group('AndroidUsageCollector', () {
    test('first poll is a baseline; later polls give per-app deltas', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      stats.totals[1000] = ('Android system', 100, 10);
      final collector = AndroidUsageCollector(interval: const Duration(milliseconds: 30));
      final batches = <List<FlowDelta>>[];
      final sub = collector.start().listen(batches.add);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      stats.totals[10123] = ('Telegram', 9000, 700);
      stats.totals[10200] = ('Instagram', 300, 30); // new app since baseline
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await sub.cancel();
      await collector.stop();
      final deltas = batches.expand((b) => b).toList();
      expect({for (final d in deltas) d.app: (d.rx, d.tx)}, {'Telegram': (4000, 200), 'Instagram': (300, 30)});
      expect(deltas.every((d) => d.remoteIp.isEmpty && d.iface == InterfaceKind.other), isTrue);
      expect(collector.hasDestinations, isFalse);

      final query = stats.calls.firstWhere((c) => c.method == 'querySummary');
      final start = (query.arguments as Map)['start'] as int;
      expect(start % const Duration(hours: 2).inMilliseconds, 0, reason: 'aligned to a stats bucket');
    });

    test('counters that go backwards (expired history) are not negative usage', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      final collector = AndroidUsageCollector(interval: const Duration(milliseconds: 20));
      final batches = <List<FlowDelta>>[];
      final sub = collector.start().listen(batches.add);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      stats.totals[10123] = ('Telegram', 10, 1);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await sub.cancel();
      await collector.stop();
      expect(batches, isEmpty);
    });

    test('setup asks for usage access until it is granted', () async {
      final collector = AndroidUsageCollector();
      stats.access = false;
      final setup = await collector.checkSetup();
      expect(setup?.actionLabel, 'Open settings');
      await collector.requestSetup();
      expect(stats.calls.map((c) => c.method), contains('openUsageAccessSettings'));
      stats.access = true;
      expect(await collector.checkSetup(), isNull);
    });

    test('revoking access stops the stream with an error', () async {
      stats.totals[1] = ('x', 1, 1);
      final collector = AndroidUsageCollector(interval: const Duration(milliseconds: 20));
      final errors = <Object>[];
      final done = Completer<void>();
      collector.start().listen((_) {}, onError: errors.add, onDone: done.complete);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      stats.access = false;
      await done.future.timeout(const Duration(seconds: 2));
      expect('${errors.single}', contains('Usage access was turned off'));
    });

    test('history: daily totals, then the stats buckets of the last two days', () async {
      stats.totals[10123] = ('Telegram', 0, 0);
      // UTC, so the test reads the same in every time zone (and across DST).
      final now = DateTime.utc(2026, 10, 26, 15, 30).toLocal();
      final from = now.subtract(const Duration(days: 4, hours: 15, minutes: 30));
      final history = await AndroidUsageCollector().history(from: from, until: now);
      final open = DateTime.utc(2026, 10, 26, 14).toLocal();
      final recentFrom = open.subtract(const Duration(hours: 46));
      expect(history.from, from);
      expect(history.liveFrom, open, reason: 'the 2-hour bucket in progress');
      expect(history.resumeFrom, open, reason: 'the buckets before it are final');
      expect(history.unseenUntil, now, reason: 'live tracking has not started');
      expect(history.validUntil, now.add(const Duration(minutes: 10)), reason: 'then checked against the live deltas');

      final usage = history.usage;
      for (var i = 1; i < usage.length; i++) {
        expect(usage[i].start, usage[i - 1].end, reason: 'periods follow each other without gaps');
      }
      expect(usage.first.start, from);
      expect(usage.last.start, open);
      final buckets = usage.where((p) => !p.start.isBefore(recentFrom)).toList();
      expect(buckets, hasLength(24), reason: '46 hours and the bucket in progress');
      expect(buckets.every((p) => p.end.difference(p.start) == const Duration(hours: 2)), isTrue);
      expect(usage.where((p) => p.start.isBefore(recentFrom)).every((p) => p.end.difference(p.start).inHours <= 25),
          isTrue, reason: 'older: a day at a time');
      expect(usage.length, lessThan(24 + 5));
      final total = usage.fold<int>(0, (s, p) => s + p.rx);
      expect(total, closeTo(1000000 * (4 + 15.5 / 24), 2000), reason: 'nothing counted twice or lost');

      final later = await AndroidUsageCollector().history(from: history.resumeFrom, until: now);
      expect(later.usage.map((p) => p.start), [open], reason: 'afterwards only what can still change');
      expect(later.from, open);

      // A bucket gets its last bytes just after it ends: it is read once more.
      final justAfter = open.add(const Duration(minutes: 2));
      final settling = await AndroidUsageCollector().history(from: open, until: justAfter);
      expect(settling.resumeFrom, open.subtract(const Duration(hours: 2)));
      expect(settling.validUntil, open.add(const Duration(minutes: 5)));
      final ending = await AndroidUsageCollector().history(from: open, until: open.add(const Duration(minutes: 115)));
      expect(ending.validUntil, open.add(const Duration(hours: 2)), reason: 'read again when the bucket ends');
    });

    test('adb\'s own traffic is listed as "Shell - Local network"', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      stats.totals[2000] = ('Shell', 900000, 90000);
      final collector = AndroidUsageCollector(interval: const Duration(milliseconds: 20));
      final now = DateTime.now();
      final current = await collector.totals(now.subtract(const Duration(hours: 1)), now.add(const Duration(hours: 2)));
      expect({for (final r in current) r.name: r.rx}, {'Telegram': 5000, 'Shell - Local network': 900000});
      final history = await collector.history(from: now.subtract(const Duration(days: 3)), until: now);
      expect(history.usage.map((p) => p.app).toSet(), {'Telegram', 'Shell - Local network'});

      final batches = <List<FlowDelta>>[];
      final sub = collector.start().listen(batches.add);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      stats.totals[2000] = ('Shell', 990000, 90000);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await sub.cancel();
      await collector.stop();
      expect([for (final d in batches.expand((b) => b)) (d.app, d.rx)], [('Shell - Local network', 90000)]);
    });

    test('a poll after Android paused the app is a new baseline, not this minute\'s traffic', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      var clock = DateTime.now();
      final collector = AndroidUsageCollector(interval: const Duration(milliseconds: 20), clock: () => clock);
      final batches = <List<FlowDelta>>[];
      final sub = collector.start().listen(batches.add);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // An hour in the background: Telegram used 4 MB meanwhile.
      clock = clock.add(const Duration(hours: 1));
      stats.totals[10123] = ('Telegram', 4005000, 500);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(batches, isEmpty);
      clock = clock.add(const Duration(milliseconds: 20));
      stats.totals[10123] = ('Telegram', 4006000, 600);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await sub.cancel();
      await collector.stop();
      expect([for (final d in batches.expand((b) => b)) (d.app, d.rx, d.tx)], [('Telegram', 1000, 100)]);
    });
  });

  group('UsageBloc on Android', () {
    late Database db;

    setUpAll(sqfliteFfiInit);
    setUp(() async {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({});
      db = await AppDatabase.openAt(inMemoryDatabasePath, factory: databaseFactoryFfiNoIsolate);
    });
    tearDown(() => db.close());

    UsageBloc bloc(AndroidUsageCollector collector) => UsageBloc(
          httpClient: () => throw UnimplementedError(),
          collectorFactory: () => collector,
          database: () async => db,
          lookup: (_) async => const IpBatchResult([]),
          reverse: null,
        );

    test('waits for usage access, then imports history once and starts', () async {
      stats.access = false;
      stats.totals[10123] = ('Telegram', 5000, 500);
      final usage = bloc(AndroidUsageCollector(interval: const Duration(milliseconds: 30)));
      await usage.initialize();
      var status = await usage.status.first;
      expect(status.state, UsageCollectorState.needsSetup);
      expect(status.hasDestinations, isFalse);
      expect(status.setup?.message, contains('Usage access'));

      stats.access = true; // granted in system settings
      await usage.reload();
      status = await usage.status.first;
      expect(status.state, UsageCollectorState.running);
      expect(status.since, isNull, reason: 'the system\'s record has no "since"');
      final syncedFrom = (await SharedPreferences.getInstance()).getInt('usageHistoryFrom')!;
      expect(syncedFrom % const Duration(hours: 2).inMilliseconds, 0);
      expect(DateTime.now().millisecondsSinceEpoch - syncedFrom, lessThan(const Duration(hours: 4).inMilliseconds));

      usage.setRange(UsageRange.last7d);
      await usage.reload();
      final view = await usage.view.first;
      expect(view.entries[UsageDimension.app]!.single.key, 'Telegram');
      // A rolling 7-day window starts mid-day, so it holds 6–7 imported days.
      expect(view.total, inInclusiveRange(6 * 1100000, 7 * 1100000), reason: 'a week of imported history');
      await usage.dispose();
    });

    Future<int> todayTotal(UsageBloc usage) async {
      usage.setRange(UsageRange.last7d);
      await usage.reload();
      return (await usage.view.first).total;
    }

    test('usage from while the app was closed is there after reopening it', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      var usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      final before = await todayTotal(usage);
      await usage.dispose(); // the app is killed

      // Three more apps used data while IRNet wasn't running.
      stats.totals[10200] = ('Instagram', 0, 0);
      stats.totals[10201] = ('YouTube', 0, 0);
      stats.totals[10202] = ('Chrome', 0, 0);
      AppSharedPreferences.resetCache();
      usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      usage.setRange(UsageRange.last7d);
      await usage.reload();
      final view = await usage.view.first;
      expect(view.entries[UsageDimension.app]!.map((e) => e.key), containsAll(['Telegram', 'Instagram', 'YouTube', 'Chrome']));
      // The fake's history gives every app the same; only the recent buckets
      // are read again, so the three new apps show up there.
      expect(view.total, greaterThan(before));
      final calls = stats.calls.where((c) => c.method == 'querySummary').length;
      await usage.dispose();

      // Reading it again changes nothing: the stored usage follows the
      // system's record, it isn't added on top.
      AppSharedPreferences.resetCache();
      usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      expect(await todayTotal(usage), closeTo(view.total, 3000));
      expect(stats.calls.where((c) => c.method == 'querySummary').length - calls, lessThan(8),
          reason: 'only the last buckets, not 30 days again');
      await usage.dispose();
    });

    test('the first sync replaces what earlier versions stored', () async {
      // An earlier version: a one-off import, then only what it saw itself.
      final store = UsageStore(db);
      final now = DateTime.now();
      final minute = now.millisecondsSinceEpoch ~/ 60000 * 60 - 600;
      await store.add({UsageKey(minute, 'Telegram', '', InterfaceKind.other): (123456789, 0)});
      await db.insert('usage_hour', {
        'ts': now.subtract(const Duration(days: 3)).millisecondsSinceEpoch ~/ 1000,
        'app': 'Telegram',
        'domain': DomainKeys.unknown,
        'country': '',
        'iface': InterfaceKind.other.index,
        'rx': 987654321,
        'tx': 0,
      });
      await db.insert('usage_hour', {
        'ts': now.subtract(const Duration(days: 45)).millisecondsSinceEpoch ~/ 1000,
        'app': 'Telegram',
        'domain': DomainKeys.unknown,
        'country': '',
        'iface': InterfaceKind.other.index,
        'rx': 777,
        'tx': 0,
      });
      SharedPreferences.setMockInitialValues({'flutter.usageImported': true});
      AppSharedPreferences.resetCache();

      stats.totals[10123] = ('Telegram', 5000, 500);
      final usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      expect(await todayTotal(usage), lessThan(8 * 1100000), reason: 'the old rows are not added on top');
      usage.setRange(UsageRange.all);
      await usage.reload();
      final all = (await usage.view.first).total;
      expect(all, inInclusiveRange(29 * 1100000 + 777, 30 * 1100000 + 777),
          reason: '30 days from the system, and what is older than it remembers stays');
      await usage.dispose();
    });

    group('stored usage follows the system\'s periods', () {
      late UsageStore store;
      late int open; // start of the 2-hour bucket in progress, seconds

      DateTime at(int seconds) => DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      PastAppUsage bucket(int start, int rx, int tx) => PastAppUsage(at(start), at(start + 7200), 'Telegram', rx, tx);
      Future<List<(int, int, int)>> rows(String table) async => [
            for (final r in await db.rawQuery('SELECT ts, rx, tx FROM $table ORDER BY ts'))
              ((r['ts'] as num).toInt(), (r['rx'] as num).toInt(), (r['tx'] as num).toInt()),
          ];

      setUp(() {
        store = UsageStore(db);
        open = DateTime.now().millisecondsSinceEpoch ~/ 7200000 * 7200;
      });

      test('finished buckets take the system\'s totals; live minutes stay in the one in progress', () async {
        final history = UsageHistory(
          from: at(open - 14400),
          liveFrom: at(open),
          resumeFrom: at(open - 7200),
          usage: [bucket(open - 14400, 801, 9), bucket(open - 7200, 1206, 18), bucket(open, 5000, 50)],
        );
        // Seen live: 300 in the last finished bucket (the system says 1206), 2000 in this one.
        await store.add({
          UsageKey(open - 120, 'Telegram', '', InterfaceKind.other): (300, 3),
          UsageKey(open, 'Telegram', '', InterfaceKind.other): (2000, 20),
        });
        for (var pass = 1; pass <= 2; pass++) {
          await store.applyHistory(history);
          final hours = await rows('usage_hour');
          expect(hours.take(2), [(open - 14400, 400, 4), (open - 10800, 401, 5)], reason: 'older: per hour');
          final recent = hours.where((r) => r.$1 >= open - 7200 && r.$1 < open).toList();
          expect(recent.length, 6 + 25 + 10, reason: 'the bucket before this one: slices, finer towards its end');
          expect((recent.first.$1, recent.last.$1), (open - 7200, open - 60));
          expect(recent.fold<int>(0, (s, r) => s + r.$2), 1206);
          expect(recent.fold<int>(0, (s, r) => s + r.$3), 18);
          expect(hours.where((r) => r.$1 >= open), [(open, 3000, 30)],
              reason: 'what the live minutes miss (pass $pass)');
          expect(await rows('usage_minute'), [(open, 2000, 20)]);
        }
        final total = (await store.records(open - 14400, open + 7200)).single;
        expect((total.rx, total.tx), (801 + 1206 + 5000, 9 + 18 + 50), reason: 'exactly the system\'s totals');
      });

      test('after reopening, the last 10 and 60 minutes hold their share of the bucket in progress', () async {
        // Opened 80 minutes into the bucket: 8 MB were used before that.
        final opened = open + 80 * 60;
        await store.applyHistory(UsageHistory(
          from: at(open),
          liveFrom: at(open),
          resumeFrom: at(open),
          unseenUntil: at(opened),
          usage: [bucket(open, 8000000, 800)],
        ));
        final slices = await rows('usage_hour');
        expect(slices.fold<int>(0, (s, r) => s + r.$2), 8000000);
        expect(slices.last, (opened - 60, 100000, 10), reason: 'by the minute just before the app opened');
        expect(slices.first, (open, 1000000, 100), reason: '10 minutes at a time further back');
        final lastHour = (await store.records(opened - 3600, opened + 1)).single;
        expect(lastHour.rx, 6000000);
        expect((await store.records(opened - 600, opened + 1)).single.rx, 1000000);

        // Live from then on: 500 kB more, which the system's total includes.
        await store.add({UsageKey(opened + 60, 'Telegram', '', InterfaceKind.other): (500000, 0)});
        await store.applyHistory(UsageHistory(
          from: at(open),
          liveFrom: at(open),
          resumeFrom: at(open),
          unseenUntil: at(opened),
          usage: [bucket(open, 8500000, 800)],
        ));
        expect((await store.records(open, open + 7200)).single.rx, 8500000, reason: 'not counted twice');
        expect((await rows('usage_hour')).every((r) => r.$1 < opened), isTrue,
            reason: 'nothing from before the app opened lands in the minutes it watched');
      });

      test('slices are merged into hours once two buckets have passed; daily totals stay put', () async {
        // A daily total at local midnight in a UTC+3:30 zone: not on a UTC hour.
        final midnight = open - 50 * 3600 + 1800;
        await db.insert('usage_hour', {
          'ts': midnight,
          'app': 'Telegram',
          'domain': DomainKeys.unknown,
          'country': '',
          'iface': InterfaceKind.other.index,
          'rx': 42,
          'tx': 0,
        });
        await store.applyHistory(UsageHistory(
          from: at(open - 7200),
          liveFrom: at(open),
          resumeFrom: at(open),
          usage: [bucket(open - 7200, 1200, 12)],
        ));
        expect(await rows('usage_hour'), hasLength(1 + 41));
        // Four hours later only the new bucket is read.
        await store.applyHistory(UsageHistory(
          from: at(open + 14400),
          liveFrom: at(open + 14400),
          resumeFrom: at(open + 14400),
          usage: [bucket(open + 14400, 10, 1)],
        ));
        expect(await rows('usage_hour'), [
          (midnight, 42, 0),
          (open - 7200, 600, 6),
          (open - 3600, 600, 6),
          (open + 14400, 10, 1),
        ]);
      });
    });

    test('usage stored as "App 10436" moves to the app\'s name once Android gives it', () async {
      final store = UsageStore(db);
      final old = DateTime.now().subtract(const Duration(days: 40)).millisecondsSinceEpoch ~/ 3600000 * 3600;
      Future<void> hour(String app, int rx) => db.insert('usage_hour', {
            'ts': old,
            'app': app,
            'domain': DomainKeys.unknown,
            'country': '',
            'iface': InterfaceKind.other.index,
            'rx': rx,
            'tx': 1,
          });
      await hour('App 10436', 2000);
      await hour('Galaxy Watch plug-in', 30); // the same hour already under the new name
      await hour('App 10999', 7); // still unknown
      await hour('Telegram', 5);
      stats.names[10436] = 'Galaxy Watch plug-in';

      final collector = AndroidUsageCollector(interval: const Duration(hours: 1));
      expect(await collector.betterNames(await store.appNames()), {'App 10436': 'Galaxy Watch plug-in'});
      expect((stats.calls.last.arguments as Map)['uids'], unorderedEquals([10436, 10999]));

      stats.totals[10123] = ('Telegram', 5000, 500);
      final usage = bloc(collector);
      await usage.initialize();
      final rows = await db.rawQuery('SELECT app, rx, tx FROM usage_hour WHERE ts = ? ORDER BY app', [old]);
      expect([for (final r in rows) (r['app'], r['rx'], r['tx'])], [
        ('App 10999', 7, 1),
        ('Galaxy Watch plug-in', 2030, 2),
        ('Telegram', 5, 1),
      ]);
      await usage.dispose();
    });

    test('usage read by a version that listed other apps is read again in full', () async {
      // An earlier build left Shell out; the marker says the past is settled.
      stats.totals[10123] = ('Telegram', 5000, 500);
      var usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      await usage.dispose();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('usageHistoryFormat'), 2);
      await prefs.setInt('usageHistoryFormat', 1);
      AppSharedPreferences.resetCache();

      stats.totals[2000] = ('Shell', 0, 0);
      final before = stats.calls.length;
      usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      expect(stats.calls.length - before, greaterThan(40), reason: '30 days again, not just the last buckets');
      usage.setRange(UsageRange.last30d);
      await usage.reload();
      final apps = {for (final e in (await usage.view.first).entries[UsageDimension.app]!) e.key: e.total};
      expect(apps['Shell - Local network'], closeTo(apps['Telegram']!, 3000), reason: 'its past is back too');
      expect(prefs.getInt('usageHistoryFormat'), 2);
      await usage.dispose();
    });

    test('app icons are fetched once per name and announced', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      stats.totals[2000] = ('Shell', 100, 10);
      stats.icons.add('Old App');
      final usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      var announced = 0;
      usage.iconsVersion.addListener(() => announced++);

      expect(usage.appIcon('Telegram'), isNull);
      await usage.requestAppIcons(['Telegram', 'Shell - Local network', 'Old App', 'Removed apps']);
      expect(usage.appIcon('Telegram'), isNotNull);
      expect(usage.appIcon('Shell - Local network'), isNotNull, reason: 'by its package: the label is just "Shell"');
      expect(usage.appIcon('Old App'), isNotNull, reason: 'not seen this run: found by its label');
      expect(usage.appIcon('Removed apps'), isNull);
      expect(announced, 1);
      final request = stats.calls.lastWhere((c) => c.method == 'appIcons');
      final asked = {for (final a in ((request.arguments as Map)['apps'] as List).cast<Map>()) a['name']: a['package']};
      expect(asked, {
        'Telegram': 'pkg.10123',
        'Shell - Local network': 'pkg.2000', // what the totals said (com.android.shell on a phone)
        'Old App': null,
        'Removed apps': null,
      });

      final calls = stats.calls.length;
      await usage.requestAppIcons(['Telegram', 'Removed apps']);
      expect(stats.calls.length, calls, reason: 'also not for the ones without an icon');
      expect(announced, 1);
      await usage.dispose();
    });

    test('Clear keeps the cleared days cleared', () async {
      stats.totals[10123] = ('Telegram', 5000, 500);
      var usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      await usage.clearHistory();
      await usage.dispose();
      AppSharedPreferences.resetCache();
      usage = bloc(AndroidUsageCollector(interval: const Duration(hours: 1)));
      await usage.initialize();
      expect(await todayTotal(usage), lessThan(250000), reason: 'only the bucket in progress comes back');
      await usage.dispose();
    });
  });
}
