import 'dart:io';

import 'system_shortcuts.dart';

ShortcutOs shortcutOs() {
  if (Platform.isWindows) return ShortcutOs.windows;
  if (Platform.isMacOS) return ShortcutOs.macos;
  if (Platform.isLinux) return ShortcutOs.linux;
  return ShortcutOs.none;
}

int macosMajor() => Platform.isMacOS ? parseMacosMajor(Platform.operatingSystemVersion) : 0;

/// XDG_CURRENT_DESKTOP, e.g. "ubuntu:GNOME" or "KDE"; null elsewhere.
String? linuxDesktop() => Platform.isLinux ? Platform.environment['XDG_CURRENT_DESKTOP'] : null;

bool isInstalled(String executable) =>
    findOnPath(executable, Platform.environment['PATH'], (path) => File(path).existsSync());

/// Detached, so the app never waits on the screen it opened. Throws when
/// the program can't be started.
Future<void> launchShortcut(ShortcutCommand command) =>
    Process.start(command.executable, command.args, mode: ProcessStartMode.detached);
