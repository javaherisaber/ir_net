import 'system_shortcuts_stub.dart' if (dart.library.io) 'system_shortcuts_native.dart' as host;

/// The desktop systems that have shortcuts. Android, iOS and the browser
/// are [none]: they get no shortcuts card.
enum ShortcutOs { windows, macos, linux, none }

/// An operating-system screen the app can open.
enum SystemShortcut {
  networkConnections,
  networkSettings,
  wifi,
  vpn,
  proxy,
  firewall,
  internetOptions,
  deviceManager,
  systemMonitor,
}

/// A program and its arguments, started detached.
class ShortcutCommand {
  const ShortcutCommand(this.executable, [this.args = const []]);

  final String executable;
  final List<String> args;

  @override
  bool operator ==(Object other) =>
      other is ShortcutCommand && other.executable == executable && _sameList(other.args, args);

  @override
  int get hashCode => Object.hash(executable, Object.hashAll(args));

  @override
  String toString() => [executable, ...args].join(' ');
}

bool _sameList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// One button of the card: what it opens, its label and how.
class ShortcutEntry {
  const ShortcutEntry(this.shortcut, this.label, this.command);

  final SystemShortcut shortcut;
  final String label;
  final ShortcutCommand command;
}

/// Windows: `start` goes through ShellExecute, so ms-settings: links open
/// and tools that ask for admin rights (Resource Monitor, Device Manager)
/// get their UAC prompt instead of failing.
ShortcutCommand _winStart(String target) => ShortcutCommand('cmd.exe', ['/c', 'start', '', target]);
ShortcutCommand _control(String applet) => ShortcutCommand('control.exe', [applet]);
ShortcutCommand _macPane(String id) => ShortcutCommand('open', ['x-apple.systempreferences:$id']);

String shortcutLabel(SystemShortcut s, ShortcutOs os) => switch (s) {
      SystemShortcut.networkConnections => os == ShortcutOs.windows ? 'Network adapters' : 'Network connections',
      SystemShortcut.networkSettings => os == ShortcutOs.windows ? 'Network status' : 'Network',
      SystemShortcut.wifi => 'Wi-Fi',
      SystemShortcut.vpn => 'VPN',
      SystemShortcut.proxy => 'Proxy',
      SystemShortcut.firewall => 'Firewall',
      SystemShortcut.internetOptions => 'Internet options',
      SystemShortcut.deviceManager => 'Device manager',
      SystemShortcut.systemMonitor => switch (os) {
          ShortcutOs.windows => 'Resource monitor',
          ShortcutOs.macos => 'Activity monitor',
          _ => 'System monitor',
        },
    };

/// The ways to open [s] on [os], best first; empty when that system has
/// no such screen. On Linux each is a separate desktop's tool, and the
/// first one installed wins. [macosMajor] picks between System Settings
/// (macOS 13 and later) and the older System Preferences panes.
List<ShortcutCommand> shortcutCommands(SystemShortcut s, ShortcutOs os, {int macosMajor = 0}) {
  switch (os) {
    case ShortcutOs.windows:
      return [
        switch (s) {
          SystemShortcut.networkConnections => _control('ncpa.cpl'),
          SystemShortcut.networkSettings => _winStart('ms-settings:network-status'),
          SystemShortcut.wifi => _winStart('ms-settings:network-wifi'),
          SystemShortcut.vpn => _winStart('ms-settings:network-vpn'),
          SystemShortcut.proxy => _winStart('ms-settings:network-proxy'),
          SystemShortcut.firewall => _control('firewall.cpl'),
          SystemShortcut.internetOptions => _control('inetcpl.cpl'),
          SystemShortcut.deviceManager => _winStart('devmgmt.msc'),
          SystemShortcut.systemMonitor => _winStart('resmon.exe'),
        }
      ];
    case ShortcutOs.macos:
      final settings = macosMajor >= 13;
      return switch (s) {
        SystemShortcut.networkSettings => [
            _macPane(settings ? 'com.apple.Network-Settings.extension' : 'com.apple.preference.network')
          ],
        // Before macOS 13, Wi-Fi and VPN were part of the Network pane.
        SystemShortcut.wifi => [if (settings) _macPane('com.apple.wifi-settings-extension')],
        SystemShortcut.vpn => [if (settings) _macPane('com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension')],
        // An anchor System Settings doesn't know still opens the Network
        // page, which lists Firewall.
        SystemShortcut.firewall => [
            _macPane(settings ? 'com.apple.Network-Settings.extension?Firewall' : 'com.apple.preference.security?Firewall')
          ],
        SystemShortcut.systemMonitor => [
            const ShortcutCommand('open', ['-a', 'Activity Monitor'])
          ],
        SystemShortcut.networkConnections ||
        SystemShortcut.proxy ||
        SystemShortcut.internetOptions ||
        SystemShortcut.deviceManager =>
          const [],
      };
    case ShortcutOs.linux:
      return switch (s) {
        SystemShortcut.networkSettings => const [
            ShortcutCommand('gnome-control-center', ['network']),
            ShortcutCommand('systemsettings', ['kcm_networkmanagement']),
            ShortcutCommand('systemsettings5', ['kcm_networkmanagement']),
            ShortcutCommand('cinnamon-settings', ['network']),
          ],
        SystemShortcut.wifi => const [ShortcutCommand('gnome-control-center', ['wifi'])],
        SystemShortcut.networkConnections => const [ShortcutCommand('nm-connection-editor')],
        SystemShortcut.proxy => const [
            ShortcutCommand('systemsettings', ['kcm_proxy']),
            ShortcutCommand('systemsettings5', ['proxy']),
          ],
        SystemShortcut.firewall => const [ShortcutCommand('firewall-config'), ShortcutCommand('gufw')],
        SystemShortcut.systemMonitor => const [
            ShortcutCommand('gnome-system-monitor', ['--show-resources-tab']),
            ShortcutCommand('plasma-systemmonitor'),
            ShortcutCommand('ksysguard'),
          ],
        SystemShortcut.vpn || SystemShortcut.internetOptions || SystemShortcut.deviceManager => const [],
      };
    case ShortcutOs.none:
      return const [];
  }
}

/// The Linux desktop a settings tool belongs to, as XDG_CURRENT_DESKTOP
/// names it (lower case); null for tools that run anywhere.
String? _linuxToolDesktop(String executable) => switch (executable) {
      'gnome-control-center' => 'gnome',
      'systemsettings' || 'systemsettings5' => 'kde',
      'cinnamon-settings' => 'cinnamon',
      _ => null,
    };

/// Whether [command] can run on the Linux [desktop] (XDG_CURRENT_DESKTOP,
/// e.g. "ubuntu:GNOME", "KDE", "X-Cinnamon"). GNOME's settings app quits
/// at once outside GNOME and Unity, and being detached we'd never know,
/// so it isn't offered there. An unknown desktop allows everything.
bool _runsOnDesktop(ShortcutCommand command, String desktop) {
  if (command.executable != 'gnome-control-center' || desktop.isEmpty) return true;
  return desktop.contains('gnome') || desktop.contains('unity');
}

/// The buttons to show on [os], in card order. On Linux a tool counts only
/// when [installed] finds it, the current [desktop]'s own tool comes first,
/// and GNOME's settings are left out on other desktops. Windows and macOS
/// always have theirs.
List<ShortcutEntry> resolveShortcuts(ShortcutOs os,
    {int macosMajor = 0, bool Function(String executable)? installed, String? desktop}) {
  final current = (desktop ?? '').toLowerCase();
  bool own(ShortcutCommand c) {
    final tool = _linuxToolDesktop(c.executable);
    return tool != null && current.contains(tool);
  }

  final entries = <ShortcutEntry>[];
  for (final s in SystemShortcut.values) {
    final commands = shortcutCommands(s, os, macosMajor: macosMajor);
    final command = os == ShortcutOs.linux
        ? [...commands.where(own), ...commands.where((c) => !own(c))]
            .where((c) => _runsOnDesktop(c, current) && (installed?.call(c.executable) ?? false))
            .firstOrNull
        : commands.firstOrNull;
    if (command != null) entries.add(ShortcutEntry(s, shortcutLabel(s, os), command));
  }
  return entries;
}

/// "Version 14.2.1 (Build 23C71)" → 14; 0 when it can't tell.
int parseMacosMajor(String operatingSystemVersion) =>
    int.tryParse(RegExp(r'(\d+)\.\d+').firstMatch(operatingSystemVersion)?.group(1) ?? '') ?? 0;

/// Whether [executable] is a file in one of [pathEnv]'s folders.
bool findOnPath(String executable, String? pathEnv, bool Function(String path) exists, {String separator = ':'}) {
  if (pathEnv == null || pathEnv.isEmpty) return false;
  for (final dir in pathEnv.split(separator)) {
    if (dir.isEmpty) continue;
    final base = dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
    if (exists('$base/$executable')) return true;
  }
  return false;
}

/// The shortcuts this device has, and a way to open them.
class SystemShortcuts {
  SystemShortcuts(this.entries, {Future<void> Function(ShortcutCommand command)? launch})
      : _launch = launch ?? host.launchShortcut;

  /// Shortcuts of the system the app runs on, found once.
  static final SystemShortcuts device = SystemShortcuts(resolveShortcuts(
    host.shortcutOs(),
    macosMajor: host.macosMajor(),
    installed: host.isInstalled,
    desktop: host.linuxDesktop(),
  ));

  final List<ShortcutEntry> entries;
  final Future<void> Function(ShortcutCommand command) _launch;

  /// Starts [entry]'s program without waiting for it. False if it could
  /// not be started.
  Future<bool> open(ShortcutEntry entry) async {
    try {
      await _launch(entry.command);
      return true;
    } catch (_) {
      return false;
    }
  }
}
