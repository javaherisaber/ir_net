import 'system_shortcuts.dart';

/// The browser can't open system screens.
ShortcutOs shortcutOs() => ShortcutOs.none;

int macosMajor() => 0;

String? linuxDesktop() => null;

bool isInstalled(String executable) => false;

Future<void> launchShortcut(ShortcutCommand command) async => throw UnsupportedError('No system shortcuts here');
