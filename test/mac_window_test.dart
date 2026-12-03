import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/system_tray.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the menu bar icon asks macOS to bring the window up (AppDelegate.showMainWindow)', () async {
    final calls = <String>[];
    const channel = MethodChannel('ir_net/window');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await showMacWindow();
    expect(calls, ['show']);
  });
}
