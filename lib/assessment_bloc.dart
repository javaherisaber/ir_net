import 'dart:async';

import 'package:rxdart/rxdart.dart';

import 'data/assessment.dart';
import 'speed_bloc.dart';
import 'utils/quality_probes.dart';

enum AssessmentPhase { idle, leaks, ping, speed, done, cancelled }

/// What the "Assess connection" card shows while (and after) it runs.
class AssessmentState {
  const AssessmentState({
    this.phase = AssessmentPhase.idle,
    this.progress = 0,
    this.status,
    this.leaks,
    this.ping,
    this.speed,
    this.leakNote,
    this.pingNote,
    this.speedNote,
    this.rating,
    this.at,
  });

  final AssessmentPhase phase;

  /// Of the whole assessment, 0…1.
  final double progress;

  /// What's happening, in a few words.
  final String? status;
  final LeakPart? leaks;
  final PingPart? ping;
  final SpeedPart? speed;

  /// Why a part wasn't measured.
  final String? leakNote;
  final String? pingNote;
  final String? speedNote;

  /// Set when done.
  final AssessmentRating? rating;

  /// When it finished.
  final DateTime? at;

  bool get running =>
      phase == AssessmentPhase.leaks || phase == AssessmentPhase.ping || phase == AssessmentPhase.speed;

  AssessmentState copyWith({
    AssessmentPhase? phase,
    double? progress,
    String? Function()? status,
    LeakPart? leaks,
    PingPart? ping,
    SpeedPart? speed,
    String? leakNote,
    String? pingNote,
    String? speedNote,
    AssessmentRating? rating,
    DateTime? at,
  }) =>
      AssessmentState(
        phase: phase ?? this.phase,
        progress: progress ?? this.progress,
        status: status == null ? this.status : status(),
        leaks: leaks ?? this.leaks,
        ping: ping ?? this.ping,
        speed: speed ?? this.speed,
        leakNote: leakNote ?? this.leakNote,
        pingNote: pingNote ?? this.pingNote,
        speedNote: speedNote ?? this.speedNote,
        rating: rating ?? this.rating,
        at: at ?? this.at,
      );
}

/// Measures download and upload for an assessment.
abstract class AssessmentThroughput {
  /// Null when the test was stopped. [onProgress] gets 0…1 and a status.
  Future<SpeedPart?> run(void Function(double progress, String? status) onProgress);

  void cancel();
}

/// Runs the Speed test screen's test, so its result shows there (and in its
/// history) too.
class SpeedTestThroughput implements AssessmentThroughput {
  SpeedTestThroughput(this.speed);

  final SpeedTestBloc speed;

  /// True while a test this started runs; one started on the Speed test
  /// screen is left alone on [cancel].
  bool _ours = false;

  @override
  Future<SpeedPart?> run(void Function(double progress, String? status) onProgress) async {
    final sub = speed.state.listen((s) => onProgress(fractionOf(s), s.status));
    try {
      // One started on the Speed test screen measures the same connection.
      if (speed.value.running) {
        await speed.state.firstWhere((s) => !s.running);
      } else {
        _ours = true;
        await speed.start();
      }
    } finally {
      _ours = false;
      await sub.cancel();
    }
    final s = speed.value;
    if (s.phase == SpeedPhase.cancelled) return null;
    return SpeedPart(
      download: s.download,
      upload: s.upload,
      server: s.server?.sponsor,
      error: s.phase == SpeedPhase.failed ? (s.failure?.title ?? 'Failed') : null,
    );
  }

  /// How far a speed test is, 0…1: finding a server and ping take a little,
  /// download and upload the rest.
  static double fractionOf(SpeedTestState s) {
    final p = (s.progress ?? 0).clamp(0.0, 1.0);
    return switch (s.phase) {
      SpeedPhase.idle || SpeedPhase.finding => 0.0,
      SpeedPhase.ping => 0.05 + 0.1 * p,
      SpeedPhase.download => 0.15 + 0.425 * p,
      SpeedPhase.upload => 0.575 + 0.425 * p,
      SpeedPhase.done || SpeedPhase.failed || SpeedPhase.cancelled => 1.0,
    };
  }

  @override
  void cancel() {
    if (_ours) speed.cancel();
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

class _Run {
  final _stop = Completer<void>();

  bool get cancelled => _stop.isCompleted;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  /// [work], or [_Cancelled] as soon as the run is cancelled.
  Future<T> guard<T>(Future<T> work) {
    if (cancelled) return Future.error(const _Cancelled());
    return Future.any([work, _stop.future.then<T>((_) => throw const _Cancelled())]);
  }
}

/// One on-demand check of the connection: the monitored sites [rounds]
/// times, ping with jitter and loss, then a speed test; rated 1–10 by
/// [AssessmentRating.of].
class AssessmentBloc {
  /// [sites]: the monitored sites' URLs. [checkSite]: true when one answers.
  /// [prober]: a fresh round-trip probe. [throughput]: null where no speed
  /// test can run, which [speedUnavailable] then explains.
  AssessmentBloc({
    required List<String> Function() sites,
    required Future<bool> Function(String url) checkSite,
    required RttProber Function() prober,
    this.throughput,
    this.speedUnavailable = 'Speed test not available here',
    this.rounds = defaultRounds,
    this.pings = defaultPings,
    this.roundGap = const Duration(seconds: 1),
    this.pingGap = const Duration(milliseconds: 250),
  })  : _sites = sites,
        _checkSite = checkSite,
        _prober = prober;

  final List<String> Function() _sites;
  final Future<bool> Function(String url) _checkSite;
  final RttProber Function() _prober;
  final AssessmentThroughput? throughput;
  final String speedUnavailable;
  final int rounds;
  final int pings;
  final Duration roundGap;
  final Duration pingGap;

  static const defaultRounds = 10;
  static const defaultPings = 20;

  /// Ping gives up after this many probes in a row without an answer, when
  /// none has answered yet: the loss is 100% either way, and each one waits
  /// for its timeout.
  static const giveUpAfter = 5;

  // Shares of the progress bar.
  static const _leakShare = 35.0;
  static const _pingShare = 15.0;
  static const _speedShare = 50.0;

  final _state = BehaviorSubject<AssessmentState>.seeded(const AssessmentState());

  Stream<AssessmentState> get state => _state.stream;
  AssessmentState get value => _state.value;

  _Run? _run;
  RttProber? _probing;
  bool _measuringSpeed = false;

  void _emit(AssessmentState s) {
    if (!_state.isClosed) _state.value = s;
  }

  /// Stops it; what was measured so far stays on screen.
  void cancel() {
    final run = _run;
    if (run == null) return;
    run.cancel();
    _probing?.close();
    // Only once it got there: earlier, a test running on the Speed test
    // screen is someone else's.
    if (_measuringSpeed) throughput?.cancel();
  }

  Future<void> start() async {
    if (value.running) return;
    final run = _run = _Run();
    final sites = _sites();
    final total = (sites.isEmpty ? 0 : _leakShare) + _pingShare + (throughput == null ? 0 : _speedShare);
    var done = 0.0;
    double at(double share, double fraction) => (done + share * fraction.clamp(0.0, 1.0)) / total;

    var s = AssessmentState(
      phase: AssessmentPhase.leaks,
      leakNote: sites.isEmpty ? 'No monitored sites' : null,
      speedNote: throughput == null ? speedUnavailable : null,
    );
    _emit(s);
    RttProber? prober;
    try {
      // The monitored sites, all at once in each round.
      if (sites.isNotEmpty) {
        var leaks = LeakPart(sites: sites.length, rounds: 0);
        _emit(s = s.copyWith(leaks: leaks, status: () => 'Checking sites, round 1 of $rounds'));
        for (var round = 0; round < rounds; round++) {
          if (round > 0 && roundGap > Duration.zero) await run.guard(Future<void>.delayed(roundGap));
          final results = await run.guard(Future.wait([for (final url in sites) _check(url)]));
          final failed = Map.of(leaks.failedSites);
          for (var i = 0; i < sites.length; i++) {
            if (!results[i]) failed[sites[i]] = (failed[sites[i]] ?? 0) + 1;
          }
          leaks = LeakPart(
            sites: sites.length,
            rounds: round + 1,
            failures: leaks.failures + results.where((ok) => !ok).length,
            failedSites: Map.unmodifiable(failed),
          );
          _emit(s = s.copyWith(
            leaks: leaks,
            progress: at(_leakShare, (round + 1) / rounds),
            status: () => round + 1 < rounds ? 'Checking sites, round ${round + 2} of $rounds' : null,
          ));
        }
        done += _leakShare;
      }

      // Ping, jitter and loss.
      final p = prober = _probing = _prober();
      final samples = <double>[];
      var lost = 0;
      _emit(s = s.copyWith(phase: AssessmentPhase.ping, status: () => 'Measuring ping'));
      for (var i = 0; i < pings; i++) {
        if (i > 0 && pingGap > Duration.zero) await run.guard(Future<void>.delayed(pingGap));
        double? ms;
        try {
          ms = await run.guard(p.probe());
        } on ProbeUnavailable catch (e) {
          // Couldn't be sent at all: that's not loss, so ping stops here.
          if (samples.isEmpty && lost == 0) _emit(s = s.copyWith(pingNote: 'Not available: $e'));
          break;
        }
        if (ms == null) {
          lost++;
        } else {
          samples.add(ms);
        }
        _emit(s = s.copyWith(ping: PingPart.of(samples, lost: lost), progress: at(_pingShare, (i + 1) / pings)));
        if (samples.isEmpty && lost >= giveUpAfter) break;
      }
      done += _pingShare;

      // Download and upload.
      final speed = throughput;
      if (speed != null) {
        _emit(s = s.copyWith(phase: AssessmentPhase.speed, status: () => 'Starting the speed test'));
        _measuringSpeed = true;
        final result = await run.guard(speed.run((fraction, status) {
          if (run.cancelled) return;
          _emit(s = s.copyWith(progress: at(_speedShare, fraction), status: () => status ?? s.status));
        }));
        if (result == null) throw const _Cancelled();
        _emit(s = s.copyWith(speed: result));
      }

      _emit(s.copyWith(
        phase: AssessmentPhase.done,
        progress: 1,
        status: () => null,
        rating: AssessmentRating.of(leaks: s.leaks, ping: s.ping, speed: s.speed),
        at: DateTime.now(),
      ));
    } on _Cancelled {
      _emit(s.copyWith(phase: AssessmentPhase.cancelled, status: () => null));
    } catch (_) {
      // Never left "running", which would keep the button on Cancel.
      _emit(s.copyWith(phase: AssessmentPhase.cancelled, status: () => null));
      rethrow;
    } finally {
      prober?.close();
      if (identical(_run, run)) {
        _run = null;
        _probing = null;
        _measuringSpeed = false;
      }
    }
  }

  Future<bool> _check(String url) async {
    try {
      return await _checkSite(url);
    } catch (_) {
      return false;
    }
  }

  Future<void> dispose() async {
    cancel();
    await _state.close();
  }
}
