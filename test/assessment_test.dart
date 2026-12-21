// "Assess connection" (issue #7): the 1–10 rating, the bloc that runs the
// site rounds, ping and speed test with fakes, and the card at phone and
// desktop widths.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/assessment_bloc.dart';
import 'package:ir_net/data/assessment.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_server.dart';
import 'package:ir_net/ui/assessment_widgets.dart';
import 'package:ir_net/ui/theme.dart';
import 'package:ir_net/utils/quality_probes.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A speed test that stays on "finding a server" until it is cancelled.
class _StuckEngine extends SpeedTestEngine {
  @override
  Future<List<SpeedServer>> fetchServers({String? search, int limit = 10, SpeedCancelToken? cancel}) {
    final done = Completer<List<SpeedServer>>();
    cancel?.onCancel(() => done.completeError(const SpeedTestCancelled()));
    return done.future;
  }
}

/// Can't send a probe at all.
class _UnavailableProber implements RttProber {
  var probes = 0;

  @override
  Future<double?> probe() async {
    probes++;
    throw const ProbeUnavailable('no socket');
  }

  @override
  void reset() {}

  @override
  void close() {}
}

/// Answers with [samples] in turn; null is a lost probe.
class _FakeProber implements RttProber {
  _FakeProber(this.samples, {this.hang = false});
  final List<double?> samples;
  final bool hang;
  var _i = 0;
  var closed = false;

  @override
  Future<double?> probe() {
    if (hang) return Completer<double?>().future;
    return Future.value(samples[_i++ % samples.length]);
  }

  @override
  void reset() {}

  @override
  void close() => closed = true;
}

class _FakeThroughput implements AssessmentThroughput {
  _FakeThroughput({this.result, this.hang = false});
  final SpeedPart? result;
  final bool hang;
  var cancelled = false;
  final _done = Completer<SpeedPart?>();

  @override
  Future<SpeedPart?> run(void Function(double progress, String? status) onProgress) {
    onProgress(0.5, 'Download');
    if (hang) return _done.future;
    onProgress(1, 'Upload');
    return Future.value(result);
  }

  @override
  void cancel() {
    cancelled = true;
    if (!_done.isCompleted) _done.complete(null);
  }
}

AssessmentBloc _bloc({
  List<String> sites = const ['https://a.test', 'https://b.test'],
  Set<String> failing = const {},
  RttProber? prober,
  AssessmentThroughput? throughput,
  int rounds = 3,
  int pings = 4,
  Future<void>? gate,
}) =>
    AssessmentBloc(
      sites: () => sites,
      checkSite: (url) async {
        if (gate != null) await gate;
        if (url == 'https://boom.test') throw StateError('socket');
        return !failing.contains(url);
      },
      prober: () => prober ?? _FakeProber([20, 30]),
      throughput: throughput,
      rounds: rounds,
      pings: pings,
      roundGap: Duration.zero,
      pingGap: Duration.zero,
    );

void main() {
  group('AssessmentRating', () {
    const perfectLeaks = LeakPart(sites: 5, rounds: 10);
    final goodPing = PingPart.of(const [20, 22, 21, 20]);
    const fastSpeed = SpeedPart(download: 80, upload: 40);

    test('a clean, fast connection rates 10/10 Excellent', () {
      final r = AssessmentRating.of(leaks: perfectLeaks, ping: goodPing, speed: fastSpeed)!;
      expect(r.value, 10);
      expect(r.grade, QualityGrade.excellent);
      expect(r.leaks, 1);
      expect(r.speed, 1);
    });

    test('nothing measured gives no rating', () {
      expect(AssessmentRating.of(), isNull);
      expect(AssessmentRating.of(leaks: const LeakPart(sites: 3, rounds: 0)), isNull);
    });

    test('every check failing, no ping answer and no speed rates 1/10 Bad', () {
      final r = AssessmentRating.of(
        leaks: const LeakPart(sites: 2, rounds: 10, failures: 20),
        ping: const PingPart(sent: 10, received: 0),
        speed: const SpeedPart(error: 'Failed'),
      )!;
      expect(r.value, 1);
      expect(r.grade, QualityGrade.bad);
      expect(r.ping, 0);
      expect(r.speed, 0);
    });

    test('a part left out shares its weight with the others (web: no speed)', () {
      final r = AssessmentRating.of(leaks: perfectLeaks, ping: goodPing)!;
      expect(r.speed, isNull);
      expect(r.value, 10);
      final half = AssessmentRating.of(leaks: const LeakPart(sites: 2, rounds: 10, failures: 10))!;
      expect(half.value, 5);
      expect(half.grade, QualityGrade.poor);
    });

    test('site failures pull the rating down', () {
      final some = AssessmentRating.of(
          leaks: const LeakPart(sites: 5, rounds: 10, failures: 15), ping: goodPing, speed: fastSpeed)!;
      expect(some.leaks, closeTo(0.7, 1e-9));
      expect(some.value, 9);
    });

    test('speed is on a log scale between floor and top', () {
      expect(AssessmentRating.speedScoreOf(const SpeedPart(download: 0.5, upload: 0.25)), 0);
      expect(AssessmentRating.speedScoreOf(const SpeedPart(download: 50, upload: 25)), 1);
      // Halfway on the log scale: 5 Mbps down, 2.5 up.
      expect(AssessmentRating.speedScoreOf(const SpeedPart(download: 5, upload: 2.5)), closeTo(0.5, 1e-9));
      // Upload didn't finish: only download counts.
      expect(AssessmentRating.speedScoreOf(const SpeedPart(download: 50)), closeTo(0.6, 1e-9));
    });

    test('ping uses the Network quality score, so high ping and loss score lower', () {
      final slow = AssessmentRating.pingScoreOf(PingPart.of(const [400, 420, 380], lost: 1))!;
      final fast = AssessmentRating.pingScoreOf(goodPing)!;
      expect(fast, greaterThan(0.9));
      expect(slow, lessThan(fast));
      expect(AssessmentRating.pingScoreOf(const PingPart(sent: 0, received: 0)), isNull);
    });

    test('grades follow the Network quality labels on 10 points', () {
      expect([for (var v = 1; v <= 10; v++) AssessmentRating.gradeOf(v).label], [
        'Bad', 'Bad', 'Bad', 'Poor', 'Poor', 'Fair', 'Fair', 'Good', 'Excellent', 'Excellent', //
      ]);
    });
  });

  group('PingPart', () {
    test('average, jitter between consecutive samples, and loss', () {
      final p = PingPart.of(const [10, 20, 10, 30], lost: 1);
      expect(p.sent, 5);
      expect(p.received, 4);
      expect(p.ping, 17.5);
      expect(p.jitter, closeTo((10 + 10 + 20) / 3, 1e-9));
      expect(p.lossPercent, 20);
    });

    test('all lost', () {
      final p = PingPart.of(const [], lost: 3);
      expect(p.received, 0);
      expect(p.ping, isNull);
      expect(p.lossPercent, 100);
    });
  });

  group('AssessmentBloc', () {
    test('runs every round, ping and speed, then rates', () async {
      final prober = _FakeProber([20, null, 30]);
      final bloc = _bloc(
        sites: const ['https://a.test', 'https://b.test', 'https://boom.test'],
        failing: const {'https://b.test'},
        prober: prober,
        throughput: _FakeThroughput(result: const SpeedPart(download: 40, upload: 10, server: 'Irancell')),
      );
      final phases = <AssessmentPhase>[];
      final sub = bloc.state.listen((s) => phases.add(s.phase));
      await bloc.start();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      final s = bloc.value;
      expect(s.phase, AssessmentPhase.done);
      expect(s.progress, 1);
      expect(s.leaks!.rounds, 3);
      expect(s.leaks!.checks, 9);
      // b.test fails, and a check that throws counts as a failure too.
      expect(s.leaks!.failures, 6);
      expect(s.leaks!.failedSites, {'https://b.test': 3, 'https://boom.test': 3});
      expect(s.ping!.sent, 4);
      expect(s.ping!.received, 3);
      expect(s.speed!.download, 40);
      expect(s.rating, isNotNull);
      expect(s.at, isNotNull);
      expect(prober.closed, isTrue);
      expect(phases, containsAllInOrder([AssessmentPhase.leaks, AssessmentPhase.ping, AssessmentPhase.speed]));
    });

    test('without a speed test (web) it rates sites and ping and says why', () async {
      final bloc = _bloc();
      await bloc.start();
      expect(bloc.value.phase, AssessmentPhase.done);
      expect(bloc.value.speed, isNull);
      expect(bloc.value.speedNote, 'Speed test not available here');
      expect(bloc.value.rating!.speed, isNull);
      expect(bloc.value.rating!.value, 10);
    });

    test('with no monitored sites it skips them', () async {
      final bloc = _bloc(sites: const []);
      await bloc.start();
      expect(bloc.value.leaks, isNull);
      expect(bloc.value.leakNote, 'No monitored sites');
      expect(bloc.value.rating!.leaks, isNull);
    });

    test('cancel stops the speed test and keeps what was measured', () async {
      final speed = _FakeThroughput(hang: true);
      final bloc = _bloc(throughput: speed);
      final run = bloc.start();
      await bloc.state.firstWhere((s) => s.phase == AssessmentPhase.speed);
      expect(bloc.value.running, isTrue);
      bloc.cancel();
      await run;
      expect(speed.cancelled, isTrue);
      expect(bloc.value.phase, AssessmentPhase.cancelled);
      expect(bloc.value.rating, isNull);
      expect(bloc.value.leaks!.rounds, 3);
      expect(bloc.value.ping, isNotNull);
    });

    test('cancel while a ping hangs closes the prober', () async {
      final prober = _FakeProber(const [], hang: true);
      final bloc = _bloc(sites: const [], prober: prober);
      final run = bloc.start();
      await bloc.state.firstWhere((s) => s.phase == AssessmentPhase.ping);
      bloc.cancel();
      await run;
      expect(bloc.value.phase, AssessmentPhase.cancelled);
      expect(prober.closed, isTrue);
    });

    test('cancel before the speed test leaves the Speed test screen\'s own test alone', () async {
      final speed = _FakeThroughput(hang: true);
      final gate = Completer<void>();
      final bloc = _bloc(throughput: speed, gate: gate.future);
      final run = bloc.start();
      await bloc.state.firstWhere((s) => s.phase == AssessmentPhase.leaks);
      bloc.cancel();
      await run;
      gate.complete();
      expect(bloc.value.phase, AssessmentPhase.cancelled);
      expect(speed.cancelled, isFalse);
    });

    test('lost probes give up early: the loss is 100% either way', () async {
      final bloc = _bloc(sites: const [], prober: _FakeProber(const [null]), pings: 20);
      await bloc.start();
      expect(bloc.value.phase, AssessmentPhase.done);
      expect(bloc.value.ping!.sent, AssessmentBloc.giveUpAfter);
      expect(bloc.value.ping!.lossPercent, 100);
      expect(bloc.value.rating!.ping, 0);
    });

    test('a probe that can\'t be sent is not loss: ping is left out with a note', () async {
      final prober = _UnavailableProber();
      final bloc = _bloc(sites: const ['https://a.test'], prober: prober, pings: 20);
      await bloc.start();
      expect(prober.probes, 1);
      expect(bloc.value.phase, AssessmentPhase.done);
      expect(bloc.value.ping, isNull);
      expect(bloc.value.pingNote, 'Not available: no socket');
      expect(bloc.value.rating!.ping, isNull);
      expect(bloc.value.rating!.value, 10);
    });

    test('an unexpected error doesn\'t leave it running', () async {
      final bloc = AssessmentBloc(
        sites: () => const [],
        checkSite: (_) async => true,
        prober: () => throw StateError('boom'),
        pingGap: Duration.zero,
      );
      await expectLater(bloc.start(), throwsStateError);
      expect(bloc.value.running, isFalse);
      expect(bloc.value.phase, AssessmentPhase.cancelled);
    });

    test('a second start while running does nothing', () async {
      var checks = 0;
      final gate = Completer<void>();
      final bloc = AssessmentBloc(
        sites: () => const ['https://a.test'],
        checkSite: (_) async {
          checks++;
          await gate.future;
          return true;
        },
        prober: () => _FakeProber([20]),
        rounds: 1,
        pings: 1,
        roundGap: Duration.zero,
        pingGap: Duration.zero,
      );
      final run = bloc.start();
      await bloc.start();
      gate.complete();
      await run;
      expect(checks, 1);
      expect(bloc.value.phase, AssessmentPhase.done);
    });
  });

  group('SpeedTestThroughput', () {
    setUp(() {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({});
    });

    test('cancel stops a test it started', () async {
      final speed = SpeedTestBloc(proxy: () => null, engine: (_) => _StuckEngine());
      addTearDown(speed.dispose);
      final throughput = SpeedTestThroughput(speed);
      final run = throughput.run((_, __) {});
      await speed.state.firstWhere((s) => s.running);
      throughput.cancel();
      expect(await run, isNull);
      expect(speed.value.phase, SpeedPhase.cancelled);
    });

    test('cancel leaves alone a test started on the Speed test screen', () async {
      final speed = SpeedTestBloc(proxy: () => null, engine: (_) => _StuckEngine());
      addTearDown(speed.dispose);
      final own = speed.start();
      await speed.state.firstWhere((s) => s.running);
      final throughput = SpeedTestThroughput(speed);
      final progress = <double>[];
      final run = throughput.run((p, _) => progress.add(p));
      throughput.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(speed.value.running, isTrue);
      expect(progress, isNotEmpty, reason: 'it follows the running test');
      speed.cancel();
      await own;
      expect(await run, isNull);
    });

    test('progress: finding and ping take a little, download and upload the rest', () {
      expect(SpeedTestThroughput.fractionOf(const SpeedTestState(phase: SpeedPhase.finding)), 0);
      expect(SpeedTestThroughput.fractionOf(const SpeedTestState(phase: SpeedPhase.download, progress: 1)),
          closeTo(0.575, 1e-9));
      expect(SpeedTestThroughput.fractionOf(const SpeedTestState(phase: SpeedPhase.upload, progress: 1)), 1);
      expect(SpeedTestThroughput.fractionOf(const SpeedTestState(phase: SpeedPhase.failed)), 1);
    });
  });

  group('AssessmentCard', () {
    setUpAll(() {
      // The global AppBloc creates a system-tray window handle on construction.
      TestWidgetsFlutterBinding.ensureInitialized();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('flutter/system_tray/app_window'), (call) async => null);
    });

    Future<void> pump(WidgetTester tester, Size size, {required bool compact}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: AssessmentCard(compact: compact),
          ),
        ),
      ));
      await tester.pump();
    }

    for (final (name, size, compact) in [
      ('phone', const Size(360, 900), true),
      ('desktop', const Size(900, 900), false),
    ]) {
      testWidgets('$name: idle, running with Cancel, then N/10 with a breakdown', (tester) async {
        final speed = _FakeThroughput(hang: true);
        bloc.assessment = _bloc(throughput: speed);
        await pump(tester, size, compact: compact);

        expect(find.text('Assess connection'), findsOneWidget);
        expect(find.text('Assess'), findsOneWidget);

        await tester.tap(find.text('Assess'));
        await tester.pump();
        await tester.pump();
        await tester.runAsync(() => bloc.assessment.state.firstWhere((s) => s.phase == AssessmentPhase.speed));
        await tester.pump();
        expect(find.text('Cancel'), findsOneWidget);
        expect(find.text('Download'), findsOneWidget, reason: 'the speed test status shows');

        // Finish the speed test with a result.
        speed._done.complete(const SpeedPart(download: 30, upload: 8));
        await tester.runAsync(() => bloc.assessment.state.firstWhere((s) => !s.running));
        await tester.pump();

        final rating = bloc.assessment.value.rating!;
        expect(find.text('${rating.value}/10', findRichText: true), findsOneWidget);
        expect(find.text(rating.grade.label), findsOneWidget);
        final label = tester.renderObject<RenderParagraph>(find.text(rating.grade.label));
        expect(label.didExceedMaxLines, isFalse, reason: 'the grade fits, not cut with "…"');
        expect(find.text('Site leaks'), findsOneWidget);
        expect(find.text('0 of 6 checks failed'), findsOneWidget);
        expect(find.text('Ping'), findsOneWidget);
        expect(find.textContaining('jitter'), findsOneWidget);
        expect(find.text('↓ 30 Mbps · ↑ 8.0 Mbps'), findsOneWidget);
        expect(find.text('Assess again'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('cancelled: no rating, a note instead', (tester) async {
      final speed = _FakeThroughput(hang: true);
      bloc.assessment = _bloc(throughput: speed);
      await pump(tester, const Size(360, 900), compact: true);
      await tester.tap(find.text('Assess'));
      await tester.runAsync(() => bloc.assessment.state.firstWhere((s) => s.phase == AssessmentPhase.speed));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.runAsync(() => bloc.assessment.state.firstWhere((s) => !s.running));
      await tester.pump();
      expect(speed.cancelled, isTrue);
      expect(find.text('Stopped before the end, so there is no rating'), findsOneWidget);
      expect(find.textContaining('/10', findRichText: true), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
