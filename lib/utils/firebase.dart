import 'dart:async';
import 'dart:io' show Platform;

import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Firebase Crashlytics and Analytics, on Android only.
///
/// third_party/firebase holds only the Android side of the Firebase plugins,
/// so the other builds carry no Firebase at all, and every call here returns
/// at once there. On Android, Firebase starts only when the build had
/// android/app/google-services.json (git-ignored); without it [init] fails
/// quietly and the rest stays a no-op too.
class AppFirebase {
  AppFirebase._();

  static bool get supported => !kIsWeb && Platform.isAndroid;

  static bool _ready = false;

  /// Firebase started: Android, built with google-services.json.
  static bool get ready => _ready;

  /// Starts Firebase and sends Flutter errors and uncaught async errors to
  /// Crashlytics.
  ///
  /// Call it before Sentry starts: Sentry keeps the handlers set here and
  /// calls them after its own, so both see every error.
  static Future<void> init() async {
    if (!supported) return;
    try {
      await Firebase.initializeApp();
    } catch (e) {
      debugPrint('Firebase is off: $e');
      return;
    }
    _ready = true;
    final crashlytics = FirebaseCrashlytics.instance;
    try {
      // Errors while developing (hot reload) would only be noise.
      await crashlytics.setCrashlyticsCollectionEnabled(!kDebugMode);
    } catch (e) {
      debugPrint('Crashlytics: $e');
    }
    // Prints the error too, as Flutter's default handler does.
    FlutterError.onError = crashlytics.recordFlutterFatalError;
    final previous = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      unawaited(crashlytics.recordError(error, stack, fatal: true));
      // Not handled here: Flutter still prints it, and Sentry still reports
      // it as unhandled.
      return previous?.call(error, stack) ?? false;
    };
  }
}

/// Analytics events and screen views. Each call is a no-op unless Firebase
/// started ([AppFirebase.ready]), so off Android it never reaches Firebase.
///
/// Events carry no IPs, server names or other personal data.
class Analytics {
  Analytics._();

  /// Gets every event and screen view instead of Firebase (tests).
  @visibleForTesting
  static void Function(String name, Map<String, Object> parameters)? debugLog;

  @visibleForTesting
  static void debugReset() {
    debugLog = null;
    _screen = null;
    _tab = null;
  }

  static String? _screen;
  static String? _tab;

  static void event(String name, [Map<String, Object> parameters = const {}]) {
    final log = debugLog;
    if (log != null) return log(name, parameters);
    if (!AppFirebase.ready) return;
    _send(FirebaseAnalytics.instance.logEvent(name: name, parameters: parameters));
  }

  /// The screen now in front; logged when it changes.
  static void screen(String name) {
    if (name == _screen) return;
    _screen = name;
    final log = debugLog;
    if (log != null) return log('screen_view', {'screen_name': name});
    if (!AppFirebase.ready) return;
    _send(FirebaseAnalytics.instance.logScreenView(screenName: name, screenClass: name));
  }

  /// The phone's bottom-bar tab: the screen in front, and again when a
  /// screen opened over it closes.
  static void tab(String name) {
    _tab = name;
    screen(name);
  }

  static void _send(Future<void> call) =>
      unawaited(call.catchError((Object e) => debugPrint('Analytics: $e')));
}

/// Logs a screen view when a page with a name opens, and the page below
/// when it closes. The first page (Home's tabs) reports [Analytics.tab].
/// Dialogs and pages without a name are left out.
class ScreenObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _show(newRoute);

  void _show(Route<dynamic>? route) {
    if (route is! PageRoute) return;
    if (route.isFirst) {
      final tab = Analytics._tab;
      if (tab != null) Analytics.screen(tab);
      return;
    }
    final name = route.settings.name;
    if (name != null) Analytics.screen(name);
  }
}
