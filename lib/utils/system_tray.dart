import 'dart:async';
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

  /// Whether the tray icon is in. Windows refuses it while the taskbar isn't
  /// up yet (IRNet started with Windows), and then refuses every change to
  /// it too ("Bad Arguments"), so changes wait here until it is.
  bool _trayReady = false;
  bool _trayMenuSet = false;
  bool _trayFirstInit = true;
  bool _trayDestroyed = false;

  /// Whether the icon was ever added. A refused update makes the tray not
  /// ready, but Explorer may have put the icon back by itself, so exit
  /// still takes it away.
  bool _trayAdded = false;
  int _trayAttempts = 0;
  Timer? _trayRetry;
  String _trayTooltip = 'IRNet: NOT READY';
  String? _trayImage;

  /// How long to wait before adding the tray icon again after a refusal.
  @visibleForTesting
  Duration trayRetryDelay = const Duration(seconds: 5);

  void updateSysTrayIcon(String tooltip, String iconPath) => _setTray(tooltip: tooltip, image: iconPath);

  /// Shows [tooltip] and [image] in the tray now, or once its icon is in.
  /// False when the tray refused them.
  Future<bool> _setTray({String? tooltip, String? image}) async {
    final systemTray = _systemTray;
    if (systemTray == null) return true;
    if (tooltip != null) _trayTooltip = tooltip;
    if (image != null) _trayImage = image;
    if (!_trayReady) return true;
    try {
      if (tooltip != null) await systemTray.setToolTip(tooltip);
      if (image != null) await systemTray.setImage(image);
      return true;
    } on PlatformException catch (ex) {
      // On Windows the icon is gone: Explorer restarted and adding it back
      // failed. Add it again the way it was added at start.
      debugPrint('Could not update the tray icon => $ex');
      _retryTray();
      return false;
    }
  }

  /// Adds the icon again later, less often the more tries it has taken.
  void _retryTray() {
    if (_trayDestroyed || (_trayRetry?.isActive ?? false)) return;
    _trayReady = false;
    final wait = trayRetryDelay * (++_trayAttempts).clamp(1, 12);
    _trayRetry = Timer(wait, initSystemTray);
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

  void setSystemTrayStatusToOffline() => _setTray(tooltip: 'IRNet: OFFLINE', image: _getIcon('assets/offline'));

  void setSystemTrayStatusToNetworkError() =>
      _setTray(tooltip: 'IRNet: Network error', image: _getIcon('assets/network_error'));

  Future<void> destroySystemTray() async {
    // A try at adding the icon may be under way: it sees this and takes
    // the icon away again rather than leave it behind after exit.
    _trayDestroyed = true;
    _trayRetry?.cancel();
    _trayReady = false;
    if (!_trayAdded) return;
    await _removeTrayIcon();
  }

  Future<void> _removeTrayIcon() async {
    try {
      await _systemTray?.destroy();
    } on PlatformException catch (ex) {
      debugPrint('Could not remove the tray icon => $ex');
    }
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
    if (systemTray == null || appWindow == null || _trayDestroyed) {
      return;
    }
    _trayRetry?.cancel();
    final first = _trayFirstInit;
    _trayFirstInit = false;
    try {
      await systemTray.initSystemTray(
        title: null,
        iconPath: _trayImage ?? _getIcon('assets/loading'),
      );
      _trayAdded = true;
      if (!_trayMenuSet) {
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
            systemTray.popUpContextMenu().catchError((Object ex) => debugPrint('Could not open the tray menu => $ex'));
          }
        });
        _trayMenuSet = true;
      }
    } on PlatformException catch (ex) {
      // Windows refuses the icon until the taskbar is up: try again soon,
      // less often the longer it takes. The window stays open meanwhile, as
      // there is no tray icon to bring it back from.
      debugPrint('Could not add the tray icon => $ex');
      _retryTray();
      return;
    }
    if (_trayDestroyed) {
      await _removeTrayIcon();
      return;
    }
    _trayReady = true;
    // Only a tray that came up at start hides the window: one that came up
    // later would hide it from under someone using it.
    if (first) appWindow.hide();
    // The tries only count as done once the icon takes the status too.
    if (await _setTray(tooltip: _trayTooltip, image: _trayImage)) _trayAttempts = 0;
  }
}
