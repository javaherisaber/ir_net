// Settings that change how IRNet runs: how often the IP and the monitored
// sites are re-checked, and Launch on startup's Linux autostart entry.

import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/launch_at_login.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // AppBloc creates a system-tray window handle on construction.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('flutter/system_tray/app_window'), (call) async => null);

  group('Leak check interval', () {
    setUp(() {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({});
    });
    tearDown(() async => bloc.setLeakCheckInterval(AppSharedPreferences.defaultLeakCheckInterval));

    test('defaults to 20 s and only keeps the offered choices', () async {
      expect(await AppSharedPreferences.leakCheckInterval, 20);
      await bloc.setLeakCheckInterval(30);
      expect(await AppSharedPreferences.leakCheckInterval, 30);
      expect(await bloc.leakCheckInterval.first, 30);

      await bloc.setLeakCheckInterval(15);
      expect(await AppSharedPreferences.leakCheckInterval, 30, reason: 'not one of 10, 20, 30, 60');

      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({'flutter.leakCheckInterval': 7});
      expect(await AppSharedPreferences.leakCheckInterval, 20, reason: 'a stored value no longer offered');
    });

    test('waits one interval; a new interval starts the wait over', () {
      fakeAsync((async) {
        var waits = 0;
        void wait() => bloc.untilNextLeakCheck().then((_) => waits++);

        wait();
        async.elapse(const Duration(seconds: 19));
        expect(waits, 0);
        async.elapse(const Duration(seconds: 1));
        expect(waits, 1, reason: '20 s by default');

        // 15 s into a 20 s wait, 10 s is picked: the next check is 10 s
        // later, not 5 s (the old wait) or 20 s.
        wait();
        async.elapse(const Duration(seconds: 15));
        bloc.setLeakCheckInterval(10);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 9));
        expect(waits, 1);
        async.elapse(const Duration(seconds: 1));
        expect(waits, 2);

        // Longer: 5 s into a 10 s wait, 60 s is picked.
        wait();
        async.elapse(const Duration(seconds: 5));
        bloc.setLeakCheckInterval(60);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 59));
        expect(waits, 2);
        async.elapse(const Duration(seconds: 1));
        expect(waits, 3);

        // The same interval again changes nothing.
        wait();
        async.elapse(const Duration(seconds: 30));
        bloc.setLeakCheckInterval(60);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 30));
        expect(waits, 4);
      });
    });
  });

  group('Launch on startup on Linux', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('irnet_autostart');
      LaunchAtLogin.linuxAutostartOverride = Directory('${dir.path}/autostart');
      LaunchAtLogin.linuxExecutableOverride = '/usr/bin/ir_net/ir_net';
    });
    tearDown(() {
      LaunchAtLogin.linuxAutostartOverride = null;
      LaunchAtLogin.linuxExecutableOverride = null;
      dir.deleteSync(recursive: true);
    });

    File entry() => File('${dir.path}/autostart/${LaunchAtLogin.linuxEntryName}');

    test('writes and removes an XDG autostart entry that starts IRNet', () {
      expect(LaunchAtLogin.linuxEnabled(), isFalse);

      LaunchAtLogin.enableLinux();
      expect(LaunchAtLogin.linuxEnabled(), isTrue);
      final lines = entry().readAsLinesSync();
      expect(lines.first, '[Desktop Entry]');
      expect(lines, containsAll(['Type=Application', 'Name=IRNet', 'Exec="/usr/bin/ir_net/ir_net"', 'Icon=ir_net']));

      LaunchAtLogin.disableLinux();
      expect(entry().existsSync(), isFalse);
      expect(LaunchAtLogin.linuxEnabled(), isFalse);
      LaunchAtLogin.disableLinux(); // already gone: no error
    });

    test('an entry the desktop switched off reads as off', () {
      LaunchAtLogin.enableLinux();
      entry().writeAsStringSync('${entry().readAsStringSync()}Hidden=true\n');
      expect(LaunchAtLogin.linuxEnabled(), isFalse);

      LaunchAtLogin.enableLinux(); // turning it on again writes a fresh entry
      expect(LaunchAtLogin.linuxEnabled(), isTrue);
      entry().writeAsStringSync(
          entry().readAsStringSync().replaceAll('X-GNOME-Autostart-enabled=true', 'X-GNOME-Autostart-enabled=false'));
      expect(LaunchAtLogin.linuxEnabled(), isFalse);
    });

    test('quotes the program for the Exec key', () {
      expect(LaunchAtLogin.desktopExecQuote('/opt/IR Net/ir_net'), '"/opt/IR Net/ir_net"');
      expect(LaunchAtLogin.desktopExecQuote(r'/a"b/$c`d'), r'"/a\\"b/\\$c\\`d"');
      expect(LaunchAtLogin.desktopExecQuote(r'/a\b'), r'"/a\\\\b"');
      expect(LaunchAtLogin.desktopExecQuote('/100%/ir_net'), '"/100%%/ir_net"');
    });
  });
}
