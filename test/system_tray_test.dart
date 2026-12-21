import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/system_tray.dart';

class _Tray with AppSystemTray {
  @override
  void onSystemTrayExitButtonClick() {}

  @override
  void onSystemTrayRefreshButtonClick() {}
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late List<MethodCall> tray;
  late List<String> window;
  late int refusals;
  late int droppedUpdates;
  Completer<void>? holdInit;

  setUp(() {
    tray = [];
    window = [];
    refusals = 0;
    droppedUpdates = 0;
    holdInit = null;
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/app_window'), (call) async {
      window.add(call.method);
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/menu_manager'), (_) async => true);
    messenger.setMockMethodCallHandler(const MethodChannel('flutter/system_tray/tray'), (call) async {
      if (call.method == 'InitSystemTray') await holdInit?.future;
      // Windows refuses the icon until the taskbar is up, and then refuses
      // every change to it as well.
      if (refusals > 0 && (call.method == 'InitSystemTray' || call.method == 'SetSystemTrayInfo')) {
        if (call.method == 'InitSystemTray') refusals--;
        throw PlatformException(code: 'Bad Arguments');
      }
      // An icon Explorer dropped: changes are refused until it's added again.
      if (call.method == 'SetSystemTrayInfo' && droppedUpdates > 0) {
        droppedUpdates--;
        throw PlatformException(code: 'Bad Arguments');
      }
      tray.add(call);
      return true;
    });
  });

  tearDown(() {
    for (final name in ['app_window', 'menu_manager', 'tray']) {
      messenger.setMockMethodCallHandler(MethodChannel('flutter/system_tray/$name'), null);
    }
  });

  String? tooltipOf(MethodCall call) => (call.arguments as Map)['tooltip'] as String?;

  /// The tooltip the tray shows now (an image change sends none).
  String? shownTooltip() =>
      tooltipOf(tray.lastWhere((c) => c.method == 'SetSystemTrayInfo' && tooltipOf(c) != null));

  test('a refused tray icon is added again later, with the status set meanwhile', () async {
    refusals = 2;
    final t = _Tray()..trayRetryDelay = const Duration(milliseconds: 10);
    await t.initSystemTray();
    t.setSystemTrayStatusToOffline(); // waits: no icon yet, and no error
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(tray, isEmpty, reason: 'the second try is refused too');
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final init = tray.singleWhere((c) => c.method == 'InitSystemTray');
    // The plugin sends macOS the icon file itself (base64), not its path.
    final icon = (init.arguments as Map)['iconpath'] as String;
    if (Platform.isMacOS) {
      expect(icon, base64Encode(File('assets/offline.ico').readAsBytesSync()), reason: 'starts with the latest icon');
    } else {
      expect(icon, contains('offline'), reason: 'starts with the latest icon');
    }
    expect(shownTooltip(), 'IRNet: OFFLINE');
    expect(tray.where((c) => c.method == 'SetContextMenu'), hasLength(1));
    expect(window, isNot(contains('HideAppWindow')),
        reason: 'the window stayed up while there was no icon to bring it back, so it stays');
  });

  test('a tray that comes up at once hides the window and shows "not ready"', () async {
    final t = _Tray();
    await t.initSystemTray();
    expect(window, contains('HideAppWindow'));
    expect(shownTooltip(), 'IRNet: NOT READY');
    t.updateSysTrayIcon('IRNet: Germany', 'assets/globe.ico');
    await Future<void>.delayed(Duration.zero);
    expect(shownTooltip(), 'IRNet: Germany');
  });

  test('a refused change to the icon is not an unhandled error', () async {
    final t = _Tray();
    await t.initSystemTray();
    refusals = 1; // Windows took the icon away (Explorer restarted)
    t.setSystemTrayStatusToNetworkError();
    await Future<void>.delayed(Duration.zero);
    await t.destroySystemTray();
  });

  test('exiting while the icon is being added takes it away again, with no retry after', () async {
    final t = _Tray()..trayRetryDelay = const Duration(milliseconds: 10);
    holdInit = Completer<void>();
    final adding = t.initSystemTray();
    await Future<void>.delayed(Duration.zero);
    await t.destroySystemTray();
    holdInit!.complete();
    await adding;
    expect(tray.map((c) => c.method), containsAllInOrder(['InitSystemTray', 'DestroySystemTray']));
    expect(window, isNot(contains('HideAppWindow')));

    // A refused try that was under way doesn't schedule another.
    final refused = _Tray()..trayRetryDelay = const Duration(milliseconds: 10);
    refusals = 1;
    holdInit = Completer<void>();
    final failing = refused.initSystemTray();
    await Future<void>.delayed(Duration.zero);
    await refused.destroySystemTray();
    holdInit!.complete();
    await failing;
    final before = tray.length;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(tray.length, before, reason: 'no retry after exit');
  });

  test('an icon that drops after it was up is added again, with the latest status', () async {
    final t = _Tray()..trayRetryDelay = const Duration(milliseconds: 10);
    await t.initSystemTray();
    expect(tray.where((c) => c.method == 'InitSystemTray'), hasLength(1));

    droppedUpdates = 1; // Explorer restarted, and adding the icon back failed
    t.updateSysTrayIcon('IRNet: Germany', 'assets/globe.ico');
    await Future<void>.delayed(Duration.zero);
    t.setSystemTrayStatusToOffline(); // waits for the icon
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(tray.where((c) => c.method == 'InitSystemTray'), hasLength(2), reason: 'added again');
    expect(shownTooltip(), 'IRNet: OFFLINE', reason: 'the latest status, not the refused one');
    expect(tray.where((c) => c.method == 'SetContextMenu'), hasLength(1), reason: 'the menu is kept');
    expect(window.where((m) => m == 'HideAppWindow'), hasLength(1), reason: 'the window isn\'t hidden again');
    await t.destroySystemTray();
  });

  test('exit while the icon is being added back still takes it away', () async {
    final t = _Tray()..trayRetryDelay = const Duration(seconds: 5);
    await t.initSystemTray();
    droppedUpdates = 1; // refused, though Explorer may put the icon back by itself
    t.setSystemTrayStatusToNetworkError();
    await Future<void>.delayed(Duration.zero);
    await t.destroySystemTray();
    expect(tray.last.method, 'DestroySystemTray');
  });

  test('exit before any icon was added asks nothing of the tray', () async {
    refusals = 1;
    final t = _Tray()..trayRetryDelay = const Duration(seconds: 5);
    await t.initSystemTray();
    await t.destroySystemTray();
    expect(tray.where((c) => c.method == 'DestroySystemTray'), isEmpty);
  });
}
