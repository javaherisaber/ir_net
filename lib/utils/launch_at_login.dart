import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/utils/platform.dart';
import 'package:launch_at_startup/launch_at_startup.dart';

/// Where "Launch on startup" stands.
enum LaunchAtLoginState {
  /// IRNet starts when the user logs in.
  on,
  off,

  /// macOS: IRNet is a login item, but the user turned it off in System
  /// Settings › General › Login Items; only they can turn it back on there.
  needsApproval,

  /// This system can't: not a desktop, or macOS before 13.
  unsupported,
}

/// Starts IRNet when the user logs in.
///
/// * Windows: the `HKCU\…\Run` registry value of `launch_at_startup`
///   (set up in main.dart), as before.
/// * macOS 13+: IRNet itself as a login item (`SMAppService.mainApp`, in
///   AppDelegate.swift), listed under System Settings › General › Login Items.
/// * Linux: an XDG autostart entry, `~/.config/autostart/ir_net.desktop`,
///   which GNOME, KDE, Xfce and the other desktops read.
class LaunchAtLogin {
  LaunchAtLogin._();

  static const _channel = MethodChannel('ir_net/login_item');

  /// The autostart entry's file name on Linux.
  static const linuxEntryName = 'ir_net.desktop';

  /// Linux: the folder autostart entries go in. Tests point it elsewhere.
  @visibleForTesting
  static Directory? linuxAutostartOverride;

  /// Linux: the program the entry starts. Tests point it elsewhere.
  @visibleForTesting
  static String? linuxExecutableOverride;

  static Future<LaunchAtLoginState> state() async {
    if (!PlatformUtils.isDesktop) return LaunchAtLoginState.unsupported;
    try {
      if (Platform.isWindows) {
        return await LaunchAtStartup.instance.isEnabled() ? LaunchAtLoginState.on : LaunchAtLoginState.off;
      }
      if (Platform.isMacOS) return _macState(await _channel.invokeMethod<String>('status'));
      return linuxEnabled() ? LaunchAtLoginState.on : LaunchAtLoginState.off;
    } on Exception catch (ex) {
      debugPrint('Could not read Launch on startup => $ex');
      return LaunchAtLoginState.off;
    }
  }

  /// Turns it on or off and returns where it stands afterwards. On macOS a
  /// login item the user turned off in System Settings can't be turned back
  /// on from here: that opens Login Items and returns [needsApproval].
  static Future<LaunchAtLoginState> setEnabled(bool enabled) async {
    if (!PlatformUtils.isDesktop) return LaunchAtLoginState.unsupported;
    try {
      if (Platform.isWindows) {
        enabled ? await LaunchAtStartup.instance.enable() : await LaunchAtStartup.instance.disable();
      } else if (Platform.isMacOS) {
        return _macState(await _channel.invokeMethod<String>('setEnabled', enabled));
      } else {
        enabled ? enableLinux() : disableLinux();
      }
    } on Exception catch (ex) {
      debugPrint('Could not change Launch on startup => $ex');
    }
    return state();
  }

  /// macOS: opens System Settings › General › Login Items.
  static Future<void> openMacLoginItems() async {
    try {
      await _channel.invokeMethod<void>('openSettings');
    } on Exception catch (ex) {
      debugPrint('Could not open Login Items => $ex');
    }
  }

  static LaunchAtLoginState _macState(String? status) {
    switch (status) {
      case 'enabled':
        return LaunchAtLoginState.on;
      case 'requiresApproval':
        return LaunchAtLoginState.needsApproval;
      case 'unsupported':
        return LaunchAtLoginState.unsupported;
      default: // notRegistered, notFound
        return LaunchAtLoginState.off;
    }
  }

  static File get _linuxEntry {
    final override = linuxAutostartOverride;
    if (override != null) return File('${override.path}/$linuxEntryName');
    final env = Platform.environment;
    final config = env['XDG_CONFIG_HOME']?.trim();
    final base = config != null && config.isNotEmpty ? config : '${env['HOME']}/.config';
    return File('$base/autostart/$linuxEntryName');
  }

  /// Whether the autostart entry is there and not switched off (desktops'
  /// startup settings may add `Hidden=true` or turn GNOME's key off instead
  /// of deleting the file).
  @visibleForTesting
  static bool linuxEnabled() {
    final file = _linuxEntry;
    if (!file.existsSync()) return false;
    final lines = file.readAsLinesSync().map((l) => l.replaceAll(' ', '').toLowerCase());
    return !lines.contains('hidden=true') && !lines.contains('x-gnome-autostart-enabled=false');
  }

  @visibleForTesting
  static void enableLinux() {
    final file = _linuxEntry;
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(linuxEntry(_linuxExecutable));
  }

  @visibleForTesting
  static void disableLinux() {
    final file = _linuxEntry;
    if (file.existsSync()) file.deleteSync();
  }

  /// The installed program: `/usr/bin/ir_net/ir_net` from the .deb. An
  /// AppImage runs from a mount that changes every time, so its own path.
  static String get _linuxExecutable {
    final override = linuxExecutableOverride;
    if (override != null) return override;
    final appImage = Platform.environment['APPIMAGE'];
    if (appImage != null && appImage.isNotEmpty) return appImage;
    return Platform.resolvedExecutable;
  }

  /// The autostart entry that starts [executable].
  @visibleForTesting
  static String linuxEntry(String executable) => '''
[Desktop Entry]
Type=Application
Name=IRNet
Comment=Start IRNet when you log in
Exec=${desktopExecQuote(executable)}
Icon=ir_net
Terminal=false
StartupNotify=false
X-GNOME-Autostart-enabled=true
''';

  /// [path] as one argument of a desktop entry's `Exec` key: in double
  /// quotes, with `"`, `` ` ``, `$` and `\` escaped, and `%` (a field code
  /// otherwise) doubled. The file's string escapes are undone before the
  /// quoting is read, so every backslash is then doubled once more.
  @visibleForTesting
  static String desktopExecQuote(String path) {
    final quoted = path.replaceAllMapped(RegExp(r'["`$\\]'), (m) => '\\${m[0]}');
    return '"${quoted.replaceAll(r'\', r'\\').replaceAll('%', '%%')}"';
  }
}
