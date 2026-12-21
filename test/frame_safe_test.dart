import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/ui/frame_safe.dart';

/// Changes its state while the frame is being painted, the way a pointer
/// event handled mid-frame does (FLUTTER-3J: "Build scheduled during frame").
class _Probe extends StatefulWidget {
  const _Probe({super.key, required this.plain});

  /// Uses setState instead of setStateSoon.
  final bool plain;

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> with FrameSafeState {
  int changes = 0;
  bool asked = false;
  SchedulerPhase? phase;

  void _ask() {
    if (asked) return;
    asked = true;
    phase = SchedulerBinding.instance.schedulerPhase;
    if (widget.plain) {
      setState(() => changes++);
    } else {
      setStateSoon(() => changes++);
    }
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
        painter: _Painter(_ask),
        child: Text('$changes', textDirection: TextDirection.ltr),
      );
}

class _Painter extends CustomPainter {
  _Painter(this.onPaint);

  final VoidCallback onPaint;

  @override
  void paint(Canvas canvas, Size size) => onPaint();

  @override
  bool shouldRepaint(_Painter oldDelegate) => false;
}

void main() {
  testWidgets('a change asked for while a frame is drawn waits for it to end', (tester) async {
    await tester.pumpWidget(const _Probe(plain: false));
    final state = tester.state<_ProbeState>(find.byType(_Probe));
    expect(state.phase, SchedulerPhase.persistentCallbacks, reason: 'asked mid-frame');
    expect(tester.takeException(), isNull);
    await tester.pump();
    expect(state.changes, 1);
    expect(find.text('1'), findsOneWidget);
  });

  testWidgets('plain setState at that moment is what fails', (tester) async {
    await tester.pumpWidget(const _Probe(plain: true));
    final error = tester.takeException();
    expect(error, isFlutterError);
    expect('$error', contains('Build scheduled during frame'), reason: 'the error Sentry reported');
  });

  testWidgets('outside a frame the change is made at once', (tester) async {
    await tester.pumpWidget(const _Probe(plain: false));
    await tester.pump();
    final state = tester.state<_ProbeState>(find.byType(_Probe));
    state.setStateSoon(() => state.changes = 5);
    expect(state.changes, 5);
  });

  testWidgets('a change that waited is dropped if the widget is gone by then', (tester) async {
    final probe = GlobalKey<_ProbeState>();
    var ran = false;
    await tester.pumpWidget(_Host(probe: probe, show: true, onHide: () {}));
    await tester.pump();
    // The frame that takes the probe away asks it for a change while
    // building (also mid-frame): by the time that frame ends, it is gone.
    await tester.pumpWidget(_Host(
      probe: probe,
      show: false,
      onHide: () => probe.currentState!.runSoon(() => ran = true),
    ));
    expect(probe.currentState, isNull);
    expect(ran, isFalse);
    expect(tester.takeException(), isNull);
  });
}

class _Host extends StatelessWidget {
  const _Host({required this.probe, required this.show, required this.onHide});

  final GlobalKey<_ProbeState> probe;
  final bool show;
  final VoidCallback onHide;

  @override
  Widget build(BuildContext context) {
    if (show) return _Probe(key: probe, plain: false);
    onHide();
    return const SizedBox();
  }
}
