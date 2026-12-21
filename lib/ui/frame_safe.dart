import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// For state changed from pointer callbacks (hover, enter, exit, tap). A
/// pointer event can be handled while a frame is drawn (seen on macOS), when
/// setState isn't allowed ("Build scheduled during frame"); then the change
/// waits for the frame to end.
mixin FrameSafeState<T extends StatefulWidget> on State<T> {
  /// Runs [action] now, or once the frame being drawn is done (and only if
  /// this state is still mounted then).
  void runSoon(VoidCallback action) {
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      action();
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  /// [setState] with [change], now or once the frame being drawn is done.
  void setStateSoon(VoidCallback change) => runSoon(() => setState(change));
}
