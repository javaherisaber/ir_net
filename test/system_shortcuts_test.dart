import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/utils/system_shortcuts.dart';

void main() {
  group('shortcut commands', () {
    test('Windows opens control panel applets, settings pages and admin tools', () {
      List<ShortcutCommand> win(SystemShortcut s) => shortcutCommands(s, ShortcutOs.windows);
      expect(win(SystemShortcut.networkConnections), [const ShortcutCommand('control.exe', ['ncpa.cpl'])]);
      expect(win(SystemShortcut.networkSettings),
          [const ShortcutCommand('cmd.exe', ['/c', 'start', '', 'ms-settings:network-status'])]);
      expect(win(SystemShortcut.proxy).single.args.last, 'ms-settings:network-proxy');
      expect(win(SystemShortcut.wifi).single.args.last, 'ms-settings:network-wifi');
      expect(win(SystemShortcut.firewall), [const ShortcutCommand('control.exe', ['firewall.cpl'])]);
      expect(win(SystemShortcut.internetOptions), [const ShortcutCommand('control.exe', ['inetcpl.cpl'])]);
      // Through `start`, so the UAC prompt shows instead of a failed start.
      expect(win(SystemShortcut.deviceManager).single.args, ['/c', 'start', '', 'devmgmt.msc']);
      expect(win(SystemShortcut.systemMonitor).single.args, ['/c', 'start', '', 'resmon.exe']);

      final entries = resolveShortcuts(ShortcutOs.windows);
      expect(entries.map((e) => e.shortcut), SystemShortcut.values);
      expect(entries.map((e) => e.label), contains('Network adapters'));
    });

    test('macOS uses System Settings from 13 on and the old panes before', () {
      final ventura = resolveShortcuts(ShortcutOs.macos, macosMajor: 14);
      expect(ventura.map((e) => e.label), ['Network', 'Wi-Fi', 'VPN', 'Firewall', 'Activity monitor']);
      expect(ventura.first.command,
          const ShortcutCommand('open', ['x-apple.systempreferences:com.apple.Network-Settings.extension']));

      // Wi-Fi and VPN lived inside the Network pane: no separate buttons.
      final monterey = resolveShortcuts(ShortcutOs.macos, macosMajor: 12);
      expect(monterey.map((e) => e.label), ['Network', 'Firewall', 'Activity monitor']);
      expect(monterey.first.command.args.single, 'x-apple.systempreferences:com.apple.preference.network');
      expect(monterey[1].command.args.single, 'x-apple.systempreferences:com.apple.preference.security?Firewall');
    });

    test('Linux shows only the tools that are installed, first match wins', () {
      final kde = resolveShortcuts(ShortcutOs.linux,
          installed: {'systemsettings', 'nm-connection-editor', 'plasma-systemmonitor'}.contains);
      expect(kde.map((e) => e.shortcut), [
        SystemShortcut.networkConnections,
        SystemShortcut.networkSettings,
        SystemShortcut.proxy,
        SystemShortcut.systemMonitor,
      ]);
      expect(kde[1].command, const ShortcutCommand('systemsettings', ['kcm_networkmanagement']));

      final gnome = resolveShortcuts(ShortcutOs.linux,
          installed: {'gnome-control-center', 'systemsettings', 'gnome-system-monitor', 'gufw'}.contains);
      final network = gnome.firstWhere((e) => e.shortcut == SystemShortcut.networkSettings);
      expect(network.command, const ShortcutCommand('gnome-control-center', ['network']));
      expect(gnome.firstWhere((e) => e.shortcut == SystemShortcut.firewall).command.executable, 'gufw');

      // GNOME's settings quit outside GNOME: on KDE, Wi-Fi (GNOME only) goes
      // and Network opens KDE's own settings instead.
      const both = {'gnome-control-center', 'systemsettings', 'cinnamon-settings'};
      final onKde = resolveShortcuts(ShortcutOs.linux, installed: both.contains, desktop: 'KDE');
      expect(onKde.map((e) => e.shortcut), isNot(contains(SystemShortcut.wifi)));
      expect(onKde.firstWhere((e) => e.shortcut == SystemShortcut.networkSettings).command.executable,
          'systemsettings');
      final onUbuntu = resolveShortcuts(ShortcutOs.linux, installed: both.contains, desktop: 'ubuntu:GNOME');
      expect(onUbuntu.firstWhere((e) => e.shortcut == SystemShortcut.networkSettings).command.executable,
          'gnome-control-center');
      expect(onUbuntu.map((e) => e.shortcut), contains(SystemShortcut.wifi));
      // Each desktop's own tool first, even when another comes earlier.
      final onCinnamon = resolveShortcuts(ShortcutOs.linux, installed: both.contains, desktop: 'X-Cinnamon');
      expect(onCinnamon.firstWhere((e) => e.shortcut == SystemShortcut.networkSettings).command,
          const ShortcutCommand('cinnamon-settings', ['network']));

      expect(resolveShortcuts(ShortcutOs.linux, installed: (_) => false), isEmpty);
      expect(resolveShortcuts(ShortcutOs.linux), isEmpty);
    });

    test('phones and the browser get none', () {
      expect(resolveShortcuts(ShortcutOs.none), isEmpty);
    });
  });

  test('macOS version is read from the OS string', () {
    expect(parseMacosMajor('Version 14.2.1 (Build 23C71)'), 14);
    expect(parseMacosMajor('Version 10.15.7 (Build 19H2)'), 10);
    expect(parseMacosMajor('Darwin'), 0);
  });

  test('a program counts as installed when a PATH folder has it', () {
    final files = {'/usr/bin/nm-connection-editor', '/opt/kde/bin/systemsettings'};
    expect(findOnPath('nm-connection-editor', '/usr/local/bin:/usr/bin', files.contains), isTrue);
    expect(findOnPath('systemsettings', '/usr/bin:/opt/kde/bin/', files.contains), isTrue);
    expect(findOnPath('gufw', '/usr/bin', files.contains), isFalse);
    expect(findOnPath('gufw', null, files.contains), isFalse);
  });

  test('open says whether the program started', () async {
    final started = <ShortcutCommand>[];
    final entries = resolveShortcuts(ShortcutOs.windows);
    final ok = SystemShortcuts(entries, launch: (c) async => started.add(c));
    expect(await ok.open(entries.first), isTrue);
    expect(started, [entries.first.command]);
    final failing = SystemShortcuts(entries, launch: (c) async => throw Exception('missing'));
    expect(await failing.open(entries.first), isFalse);
  });
}
