import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/utils/flag_tray_icon.dart';
import 'package:ir_net/utils/platform.dart';
import 'package:system_tray/system_tray.dart';
import 'package:window_manager/window_manager.dart';

/// Shows IRNet's window on macOS from wherever it is (closed, minimised,
/// behind other apps, on another Space) and makes IRNet the active app; the
/// Dock icon does the same (AppDelegate.showMainWindow). The tray plugin's
/// own "show" looks the window up once at start-up, often before it exists,
/// and window_manager's show + focus left another app in front.
Future<void> showMacWindow() async {
  try {
    await const MethodChannel('ir_net/window').invokeMethod<void>('show');
  } on MissingPluginException {
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
  }
}

mixin AppSystemTray {
  // The tray plugin only exists on desktops: creating AppWindow already calls
  // it, so on phones there are no handles and every tray call is a no-op.
  final SystemTray? _systemTray = PlatformUtils.isDesktop ? SystemTray() : null;
  final AppWindow? _appWindow = PlatformUtils.isDesktop ? AppWindow() : null;

  void onSystemTrayRefreshButtonClick();

  void onSystemTrayExitButtonClick();

  void updateSysTrayIcon(String tooltip, String iconPath) {
    _systemTray?.setToolTip(tooltip);
    _systemTray?.setImage(iconPath);
  }

  /// macOS: shows [png] in the menu bar. `system_tray`'s setImage only loads
  /// bundled assets, so this calls its channel the way setImage does, with
  /// the base64 PNG its SetSystemTrayInfo turns into the status item's image.
  Future<void> _setMacTrayImage(String tooltip, Uint8List png) async {
    try {
      await const MethodChannel('flutter/system_tray/tray').invokeMethod('SetSystemTrayInfo', {
        'title': null,
        'iconpath': base64Encode(png),
        'tooltip': tooltip,
        'is_template': false,
      });
    } on Exception catch (ex) {
      debugPrint('Could not set the menu bar flag => $ex');
    }
  }

  String _getIcon(String iconPath) {
    if (Platform.isLinux) {
      return '$iconPath.png';
    } else {
      return '$iconPath.ico';
    }
  }

  void updateIconWhenCountryLoaded(
      bool foundLeak, bool isIran, String? countryCode, String tooltip) async {
    if (_systemTray == null) return;
    final showLeak = foundLeak && (await AppSharedPreferences.showLeakInSysTray);
    if (await AppSharedPreferences.showCountryFlagInSysTray) {
      if (Platform.isMacOS) {
        final png = await FlagTrayIcon.pngFor(countryCode, leaked: showLeak);
        if (png != null) {
          await _setMacTrayImage(tooltip, png);
          return;
        }
      } else {
        final flagIcon = await FlagTrayIcon.pathFor(countryCode, leaked: showLeak);
        if (flagIcon != null) {
          updateSysTrayIcon(tooltip, flagIcon);
          return;
        }
      }
      // Unknown country: keep the default icons below.
    }
    var globIcon = _getIcon('assets/globe');
    if (showLeak) {
      globIcon = _getIcon('assets/globe_leaked');
    }
    final iconPath = isIran ? _getIcon('assets/iran') : globIcon;
    updateSysTrayIcon(tooltip, iconPath);
  }

  void setSystemTrayStatusToOffline() {
    _systemTray?.setImage(_getIcon('assets/offline'));
    _systemTray?.setToolTip('IRNet: OFFLINE');
  }

  void setSystemTrayStatusToNetworkError() {
    _systemTray?.setImage(_getIcon('assets/network_error'));
    _systemTray?.setToolTip('IRNet: Network error');
  }

  void destroySystemTray() {
    _systemTray?.destroy();
  }

  /// Brings IRNet's window to the front.
  Future<void> _showWindow() async {
    if (Platform.isMacOS) {
      await showMacWindow();
    } else {
      _appWindow?.show();
    }
  }

  Future<void> _hideWindow() async {
    if (Platform.isMacOS) {
      await windowManager.hide();
    } else {
      _appWindow?.hide();
    }
  }

  Future<void> initSystemTray() async {
    final systemTray = _systemTray;
    final appWindow = _appWindow;
    if (systemTray == null || appWindow == null) {
      return;
    }
    await systemTray.initSystemTray(
      title: null,
      iconPath: _getIcon('assets/loading'),
    );
    final Menu menu = Menu();
    await menu.buildFrom([
      MenuItemLabel(label: 'Show', onClicked: (menuItem) => _showWindow()),
      MenuItemLabel(label: 'Hide', onClicked: (menuItem) => _hideWindow()),
      MenuItemLabel(
        label: 'Refresh',
        onClicked: (menuItem) {
          onSystemTrayRefreshButtonClick();
        },
      ),
      MenuItemLabel(
        label: 'Exit',
        onClicked: (menuItem) => onSystemTrayExitButtonClick(),
      ),
    ]);

    await systemTray.setContextMenu(menu);
    systemTray.registerSystemTrayEventHandler((eventName) {
      debugPrint("eventName: $eventName");
      if (eventName == kSystemTrayEventClick) {
        _showWindow();
      } else if (eventName == kSystemTrayEventRightClick) {
        systemTray.popUpContextMenu();
      }
    });

    appWindow.hide();
    systemTray.setToolTip('IRNet: NOT READY');
  }
}
