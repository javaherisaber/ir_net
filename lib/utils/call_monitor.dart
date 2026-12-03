import 'dart:async';
import 'dart:io' show SocketException;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:ir_net/data/call_quality.dart';
import 'package:rxdart/rxdart.dart';

import 'call_tester.dart';
import 'quality_probes.dart' show ProbeUnavailable;

/// One second of the call monitor.
class CallSecond {
  const CallSecond({
    required this.at,
    required this.sent,
    required this.received,
    required this.late,
    this.rttMs,
    this.minRttMs,
    this.maxRttMs,
    this.jitterMs,
  });

  /// When the second started.
  final DateTime at;
  final int sent;
  final int received;

  /// Replies that came back too late for a call's playout buffer.
  final int late;

  /// Median, fastest and slowest round trip.
  final double? rttMs;
  final double? minRttMs;
  final double? maxRttMs;
  final double? jitterMs;

  double get lossPercent => sent == 0 ? 0 : (sent - received) * 100 / sent;

  /// Lost or too late: what a call misses.
  double get missedPercent => sent == 0 ? 0 : (sent - received + late) * 100 / sent;
}

/// A run of lost or late packets long enough to hear as a gap in a call.
class CallDropout {
  const CallDropout(this.at, this.length);
  final DateTime at;
  final Duration length;
}

enum CallMonitorStatus { idle, starting, running, stopped, failed }

/// What the call monitor has seen so far.
class CallMonitorState {
  const CallMonitorState({
    this.status = CallMonitorStatus.idle,
    this.startedAt,
    this.elapsed = Duration.zero,
    this.seconds = const [],
    this.sent = 0,
    this.received = 0,
    this.recent,
    this.session,
    this.worstVoiceMos,
    this.dropouts = const [],
    this.dropoutCount = 0,
    this.longestDropout = Duration.zero,
    this.viaVpn = false,
    this.error,
  });

  final CallMonitorStatus status;
  final DateTime? startedAt;
  final Duration elapsed;

  /// The last [CallMonitor.keep] of finished seconds, oldest first.
  final List<CallSecond> seconds;

  /// Packets whose verdict is in, and the replies among them.
  final int sent;
  final int received;

  /// The packets of the last [CallMonitor.window]: the call right now.
  final CallTestResult? recent;

  /// Every packet of the call, once it has stopped.
  final CallTestResult? session;

  /// The lowest voice MOS a full window has had.
  final double? worstVoiceMos;

  /// The latest gaps, newest first (at most [CallMonitor.keepDropouts]).
  final List<CallDropout> dropouts;
  final int dropoutCount;
  final Duration longestDropout;

  /// The packets go through the VPN's SOCKS5 UDP (Android Tunnel mode).
  final bool viaVpn;
  final String? error;

  bool get active => status == CallMonitorStatus.starting || status == CallMonitorStatus.running;

  /// Several seconds in and nothing came back: UDP doesn't get through.
  bool get udpBlocked => sent >= 30 && received == 0;
}

/// Watches the connection during a real call: a voice-sized UDP packet to a
/// STUN server every [spacing], each second's delay, jitter and loss, and the
/// MOS a call would get over the last [window].
///
/// It runs until stopped (or for [maxDuration]), wherever the app is, since
/// the call itself is in another app.
class CallMonitor {
  CallMonitor({
    required CallTester tester,
    this.spacing = const Duration(milliseconds: 100),
    this.window = const Duration(seconds: 30),
    this.keep = const Duration(minutes: 2),
    this.lossTimeout = const Duration(seconds: 1),
    this.lateAfter = const Duration(milliseconds: 120),
    this.dropoutPackets = 3,
    this.maxDuration = const Duration(hours: 3),
    this.warmUp = const Duration(seconds: 1),
    int Function()? micros,
  })  : _tester = tester,
        _micros = micros ?? _systemMicros;

  final CallTester _tester;

  /// A monotonic clock in µs (tests pass a fake one).
  final int Function() _micros;
  static final _watch = Stopwatch()..start();
  static int _systemMicros() => _watch.elapsedMicroseconds;

  /// 100 ms: 10 packets of 160 bytes a second, about 13 kbps each way, a
  /// fraction of the call's own traffic.
  final Duration spacing;
  final Duration window;
  final Duration keep;
  final Duration lossTimeout;

  /// A reply this much slower than the window's median misses the playout
  /// buffer, as in [CallTester].
  final Duration lateAfter;

  /// Missed packets in a row that count as a dropout (300 ms of silence).
  final int dropoutPackets;
  final Duration maxDuration;

  /// Packets sent this early only open the path: a new UDP flow through a
  /// VPN can take most of a second to settle (replies of 400–800 ms), which
  /// is the monitor's own start, not the call's.
  final Duration warmUp;

  static const keepDropouts = 20;

  final _state = BehaviorSubject<CallMonitorState>.seeded(const CallMonitorState());

  Stream<CallMonitorState> get state => _state.stream;
  CallMonitorState get value => _state.value;

  int _generation = 0;
  CallPath? _path;
  StreamSubscription<Uint8List>? _replies;
  Timer? _sender;
  Timer? _ticker;
  int _t0 = 0;
  DateTime _startedAt = DateTime.now();
  Uint8List _salt = Uint8List(8);

  // Per packet, by sequence number.
  final _sentAt = <int>[];
  final _rtt = <double?>[];

  /// Packets whose verdict is in (replied, or [lossTimeout] passed).
  int _settled = 0;

  /// Of those, the ones past [warmUp], and the replies among them.
  int _counted = 0;
  int _received = 0;
  final _seconds = <CallSecond>[];
  final _bucket = <int>[];
  int _bucketSecond = 0;
  double? _median;
  int _run = 0;
  int _runStart = 0;
  final _dropouts = <CallDropout>[];
  int _dropoutCount = 0;
  Duration _longest = Duration.zero;
  double? _worstVoice;
  CallTestResult? _recent;
  CallTestResult? _session;
  Duration? _stoppedAfter;

  Future<void> start() async {
    if (value.active) return;
    final generation = ++_generation;
    _emit(CallMonitorState(status: CallMonitorStatus.starting, viaVpn: _tester.viaProxy));
    final CallPath path;
    try {
      path = await _tester.openPath();
    } on ProbeUnavailable catch (e) {
      if (generation == _generation) _emit(CallMonitorState(status: CallMonitorStatus.failed, error: e.message));
      return;
    } catch (e) {
      if (generation == _generation) {
        _emit(CallMonitorState(status: CallMonitorStatus.failed, error: 'The call monitor couldn\'t start: $e'));
      }
      return;
    }
    if (generation != _generation) {
      path.close();
      return;
    }
    _closePath(); // a stop still waiting for its last replies
    _reset();
    _path = path;
    _salt = _tester.newSalt();
    _t0 = _micros();
    _startedAt = DateTime.now();
    _replies = path.datagrams.listen(_onReply, onError: (Object e) => debugPrint('Call monitor: $e'));
    _sender = Timer.periodic(spacing, (_) => _send());
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _send();
    _emitNow(CallMonitorStatus.running);
  }

  Future<void> stop() async {
    if (!value.active) return;
    final generation = ++_generation;
    final wasRunning = value.status == CallMonitorStatus.running;
    _sender?.cancel();
    _sender = null;
    _ticker?.cancel();
    _ticker = null;
    if (!wasRunning) {
      _emit(const CallMonitorState());
      return;
    }
    _stoppedAfter = Duration(microseconds: _now);
    _emitNow(CallMonitorStatus.stopped);
    // The last packets' replies.
    await Future<void>.delayed(lossTimeout);
    if (generation != _generation) return; // started again meanwhile
    _tick(all: true);
    _closePath();
    _emitNow(CallMonitorStatus.stopped);
  }

  void _closePath() {
    // Not awaited: the path is closed right after, which ends the stream.
    unawaited(_replies?.cancel());
    _replies = null;
    _path?.close();
    _path = null;
  }

  Future<void> dispose() async {
    await stop();
    await _state.close();
  }

  void _reset() {
    _stoppedAfter = null;
    _sentAt.clear();
    _rtt.clear();
    _settled = 0;
    _counted = 0;
    _received = 0;
    _seconds.clear();
    _bucket.clear();
    _bucketSecond = 0;
    _median = null;
    _run = 0;
    _runStart = 0;
    _dropouts.clear();
    _dropoutCount = 0;
    _longest = Duration.zero;
    _worstVoice = null;
    _recent = null;
    _session = null;
  }

  /// µs since the monitor started.
  int get _now => _micros() - _t0;

  void _send() {
    final seq = _sentAt.length;
    _sentAt.add(_now);
    _rtt.add(null);
    try {
      _path?.send(_tester.request(seq, _salt));
    } on SocketException {
      // Counts as lost, as the call's own packet would be.
    }
    if (_now > maxDuration.inMicroseconds) unawaited(stop());
  }

  void _onReply(Uint8List data) {
    final seq = CallTester.replySequence(data, _salt);
    if (seq == null || seq >= _sentAt.length || _rtt[seq] != null) return;
    final ms = (_now - _sentAt[seq]) / 1000;
    if (ms <= lossTimeout.inMilliseconds && seq >= _settled) _rtt[seq] = ms;
  }

  /// Settles the packets whose replies are in or overdue, closes the seconds
  /// they complete and scores the window. [all] settles everything (stop).
  void _tick({bool all = false}) {
    final now = _now;
    final settledBy = all ? now + 1 : now - lossTimeout.inMicroseconds;
    final from = warmUp.inMicroseconds;
    var end = _settled;
    while (end < _sentAt.length && _sentAt[end] <= settledBy) {
      end++;
    }
    var start = end;
    while (start > 0 && _sentAt[start - 1] >= math.max(from, settledBy - window.inMicroseconds)) {
      start--;
    }
    final recent = end > start ? analyzeBurst(_rtt.sublist(start, end), lateAfterMs: _lateMs) : null;
    _recent = recent ?? _recent;
    _median = recent?.rttMedian ?? _median;
    // Half a window or more: a fair verdict for "the worst moment".
    if (recent != null && (end - start) * spacing.inMicroseconds * 2 >= window.inMicroseconds) {
      final mos = recent.voice.mos;
      if (_worstVoice == null || mos < _worstVoice!) _worstVoice = mos;
    }
    for (var i = _settled; i < end; i++) {
      if (_sentAt[i] < from) continue;
      _counted++;
      final second = _sentAt[i] ~/ 1000000;
      if (_bucket.isNotEmpty && second != _bucketSecond) _closeSecond();
      _bucketSecond = second;
      _bucket.add(i);
      _settle(i);
    }
    _settled = end;
    // Every packet of the bucket's second is in.
    if (_bucket.isNotEmpty && (all || (_bucketSecond + 1) * 1000000 <= settledBy)) _closeSecond();
    if (all) {
      _endRun();
      // The whole call, scored once: up to 3 h of packets is too many to
      // score every second.
      final first = _sentAt.indexWhere((t) => t >= from);
      _session = first < 0 || first >= end ? null : analyzeBurst(_rtt.sublist(first, end), lateAfterMs: _lateMs);
    }
    if (value.status == CallMonitorStatus.running) _emitNow(CallMonitorStatus.running);
  }

  double get _lateMs => lateAfter.inMicroseconds / 1000;

  bool _missed(int i) {
    final rtt = _rtt[i];
    final median = _median;
    return rtt == null || (median != null && rtt > median + _lateMs);
  }

  void _settle(int i) {
    if (_rtt[i] != null) _received++;
    if (_missed(i)) {
      if (_run == 0) _runStart = i;
      _run++;
    } else {
      _endRun();
    }
  }

  void _endRun() {
    if (_run >= dropoutPackets) {
      final length = spacing * _run;
      _dropouts.insert(0, CallDropout(_startedAt.add(Duration(microseconds: _sentAt[_runStart])), length));
      if (_dropouts.length > keepDropouts) _dropouts.removeLast();
      _dropoutCount++;
      if (length > _longest) _longest = length;
    }
    _run = 0;
  }

  void _closeSecond() {
    final rtts = <double>[];
    var late = 0;
    double? prev;
    var jitterSum = 0.0, jitterN = 0;
    for (final i in _bucket) {
      final rtt = _rtt[i];
      if (rtt == null) continue;
      rtts.add(rtt);
      if (_median != null && rtt > _median! + _lateMs) late++;
      if (prev != null) {
        jitterSum += (rtt - prev).abs();
        jitterN++;
      }
      prev = rtt;
    }
    rtts.sort();
    _seconds.add(CallSecond(
      at: _startedAt.add(Duration(seconds: _bucketSecond)),
      sent: _bucket.length,
      received: rtts.length,
      late: late,
      rttMs: rtts.isEmpty ? null : rtts[rtts.length ~/ 2],
      minRttMs: rtts.isEmpty ? null : rtts.first,
      maxRttMs: rtts.isEmpty ? null : rtts.last,
      jitterMs: jitterN == 0 ? null : jitterSum / jitterN,
    ));
    final keepSeconds = math.max(1, keep.inSeconds);
    if (_seconds.length > keepSeconds) _seconds.removeRange(0, _seconds.length - keepSeconds);
    _bucket.clear();
  }

  void _emitNow(CallMonitorStatus status) => _emit(CallMonitorState(
        status: status,
        startedAt: _startedAt,
        elapsed: _stoppedAfter ?? Duration(microseconds: _now),
        seconds: List.unmodifiable(_seconds),
        sent: _counted,
        received: _received,
        recent: _recent,
        session: _session,
        worstVoiceMos: _worstVoice,
        dropouts: List.unmodifiable(_dropouts),
        dropoutCount: _dropoutCount,
        longestDropout: _longest,
        viaVpn: value.viaVpn,
      ));

  void _emit(CallMonitorState state) {
    if (!_state.isClosed) _state.value = state;
  }
}
