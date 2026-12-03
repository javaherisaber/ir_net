import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/call_monitor.dart';
import 'package:ir_net/utils/call_tester.dart';
import 'package:ir_net/utils/quality_probes.dart';

import 'support/call_fakes.dart';

void main() {
  CallMonitor monitor(FakeAsync async, double? Function(int seq) rtt) => CallMonitor(
        tester: ScriptedCallTester(rtt),
        micros: () => async.elapsed.inMicroseconds,
      );

  test('a clean path: ten packets a second, steady delay, a good call', () {
    fakeAsync((async) {
      final m = monitor(async, (seq) => 40 + (seq % 3) * 2);
      m.start();
      async.flushMicrotasks();
      expect(m.value.status, CallMonitorStatus.running);
      async.elapse(const Duration(seconds: 6, milliseconds: 50));

      final state = m.value;
      // Seconds finish once their last replies are overdue (1 s later).
      expect(state.seconds.length, inInclusiveRange(4, 5));
      final second = state.seconds.first;
      expect(second.sent, 10);
      expect(second.received, 10);
      expect(second.rttMs, closeTo(42, 2.1));
      expect(second.minRttMs, 40);
      expect(second.maxRttMs, 44);
      expect(second.jitterMs, greaterThan(0));
      expect(state.recent!.voice.mos, greaterThan(4.3));
      expect(state.recent!.video.mos, greaterThan(4.2));
      expect(state.dropoutCount, 0);
      expect(state.udpBlocked, isFalse);
      expect(state.elapsed.inSeconds, 6);
      m.stop();
      async.elapse(const Duration(seconds: 2));
    });
  });

  test('a burst of lost packets is a dropout; a slow reply counts as late', () {
    fakeAsync((async) {
      // 600 ms gone at 3 s, and one 400 ms straggler at 5.5 s.
      final m = monitor(async, (seq) => seq >= 30 && seq < 36 ? null : (seq == 55 ? 400 : 30));
      m.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 8));

      final state = m.value;
      expect(state.dropoutCount, 1);
      expect(state.longestDropout, const Duration(milliseconds: 600));
      expect(state.dropouts.single.length, const Duration(milliseconds: 600));
      final third = state.seconds.firstWhere((s) => s.sent - s.received > 0);
      expect(third.lossPercent, 60);
      final slow = state.seconds.firstWhere((s) => s.late > 0);
      expect(slow.late, 1);
      expect(slow.maxRttMs, 400);
      expect(state.sent, greaterThanOrEqualTo(60));
      expect(state.received, state.sent - 6);
      expect(state.session, isNull, reason: 'the whole call is scored once it stops');
      m.stop();
      async.elapse(const Duration(seconds: 2));
      final session = m.value.session!;
      expect(session.received, session.sent - 6);
      expect(session.late, 1);
    });
  });

  test('stopping settles the last packets and freezes the clock', () {
    fakeAsync((async) {
      final tester = ScriptedCallTester((_) => 25);
      final m = CallMonitor(tester: tester, micros: () => async.elapsed.inMicroseconds);
      m.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3, milliseconds: 420));
      m.stop();
      async.flushMicrotasks();
      expect(m.value.status, CallMonitorStatus.stopped);
      async.elapse(const Duration(seconds: 2));

      final state = m.value;
      expect(state.active, isFalse);
      expect(state.elapsed, const Duration(seconds: 3, milliseconds: 420));
      // All but the first second's 10, which only open the path.
      final counted = tester.sent - 10;
      expect(state.sent, counted);
      expect(state.received, counted);
      expect(state.session!.sent, counted);
      expect(state.session!.received, counted);
      expect(state.seconds.fold<int>(0, (n, s) => n + s.sent), counted);
      expect(tester.closed, isTrue);
      final sent = tester.sent;
      async.elapse(const Duration(seconds: 2));
      expect(tester.sent, sent, reason: 'nothing is sent after stopping');
    });
  });

  test('the first second only opens the path: its slow replies don\'t count', () {
    fakeAsync((async) {
      // A VPN setting up the new UDP flow: 400–800 ms at first, then 60 ms.
      final m = monitor(async, (seq) => seq < 10 ? 800.0 - seq * 40 : 60);
      m.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 12));
      final state = m.value;
      expect(state.seconds.first.at.difference(state.startedAt!), const Duration(seconds: 1));
      expect(state.recent!.late, 0);
      expect(state.recent!.rttP95, 60);
      expect(state.dropoutCount, 0);
      m.stop();
      async.elapse(const Duration(seconds: 2));
      expect(m.value.session!.late, 0);
      expect(m.value.session!.sent, m.value.sent);
    });
  });

  test('no replies at all: UDP is blocked', () {
    fakeAsync((async) {
      final m = monitor(async, (_) => null);
      m.start();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 10));
      expect(m.value.udpBlocked, isTrue);
      expect(m.value.recent!.voice.mos, 1);
      m.stop();
      async.elapse(const Duration(seconds: 2));
    });
  });

  test('a failed start says why', () {
    fakeAsync((async) {
      final m = CallMonitor(tester: _FailingTester(), micros: () => async.elapsed.inMicroseconds);
      m.start();
      async.flushMicrotasks();
      expect(m.value.status, CallMonitorStatus.failed);
      expect(m.value.error, 'UDP socket unavailable: test');
    });
  });
}

class _FailingTester extends CallTester {
  @override
  Future<CallPath> openPath() async => throw const ProbeUnavailable('UDP socket unavailable: test');
}
