import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:url_launcher/url_launcher.dart';

import 'shield_report.dart';

/// What the Connection shield reads from this device. It never reads the
/// device's position: it only asks whether location services are switched
/// on, which needs no location permission on any platform.
class ShieldDevice {
  static const _android = MethodChannel('ir_net/shield_location');

  ShieldOs get os {
    if (kIsWeb) return ShieldOs.web;
    if (Platform.isAndroid) return ShieldOs.android;
    if (Platform.isIOS) return ShieldOs.ios;
    if (Platform.isMacOS) return ShieldOs.macos;
    if (Platform.isWindows) return ShieldOs.windows;
    return ShieldOs.linux;
  }

  Future<String?> timeZone() async {
    try {
      final id = (await FlutterTimezone.getLocalTimezone()).identifier;
      return id.isEmpty || id == 'Etc/Unknown' ? null : id;
    } catch (_) {
      return null;
    }
  }

  /// Whether location services are on, or null when this device can't say.
  Future<bool?> locationServicesOn() async {
    try {
      return switch (os) {
        ShieldOs.android => await _android.invokeMethod<bool>('isEnabled'),
        // CLLocationManager.locationServicesEnabled, off the main thread.
        ShieldOs.ios || ShieldOs.macos => await GeolocatorPlatform.instance.isLocationServiceEnabled(),
        ShieldOs.windows => await _windowsLocationOn(),
        ShieldOs.linux => await _gnomeLocationOn(),
        ShieldOs.web => null,
      };
    } catch (_) {
      return null;
    }
  }

  /// Windows keeps the Location switches in the capability consent store:
  /// the device-wide "Location services" under HKLM, "Let apps access your
  /// location" under HKCU. Either one set to Deny keeps apps from it.
  static Future<bool?> _windowsLocationOn() async {
    const key = r'SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location';
    Future<String?> value(String hive) async {
      final r = await Process.run('reg', ['query', '$hive\\$key', '/v', 'Value']);
      if (r.exitCode != 0) return null;
      return parseRegValue(r.stdout.toString());
    }

    final (machine, user) = await (value('HKLM'), value('HKCU')).wait;
    if (machine == null && user == null) return null;
    return machine != 'Deny' && user != 'Deny';
  }

  /// The data of the `Value` line in `reg query … /v Value` output.
  @visibleForTesting
  static String? parseRegValue(String output) =>
      RegExp(r'^\s+Value\s+REG_\w+\s+(\S+)', multiLine: true).firstMatch(output)?.group(1);

  /// GNOME's Privacy → Location switch. Other desktops have no common one.
  static Future<bool?> _gnomeLocationOn() async {
    final r = await Process.run('gsettings', ['get', 'org.gnome.system.location', 'enabled']);
    final out = r.stdout.toString().trim();
    return r.exitCode != 0
        ? null
        : out == 'true'
            ? true
            : (out == 'false' ? false : null);
  }

  bool get canOpenLocationSettings => switch (os) {
        ShieldOs.android || ShieldOs.macos || ShieldOs.windows || ShieldOs.linux => true,
        ShieldOs.ios || ShieldOs.web => false,
      };

  bool get canOpenDateTimeSettings => canOpenLocationSettings;

  Future<void> openLocationSettings() => _open(
        android: 'openLocationSettings',
        macos: 'x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices',
        windows: 'ms-settings:privacy-location',
        gnome: 'location',
      );

  Future<void> openDateTimeSettings() => _open(
        android: 'openDateSettings',
        macos: 'x-apple.systempreferences:com.apple.Date-Time-Settings.extension',
        windows: 'ms-settings:dateandtime',
        gnome: 'datetime',
      );

  Future<void> _open(
      {required String android, required String macos, required String windows, required String gnome}) async {
    try {
      switch (os) {
        case ShieldOs.android:
          await _android.invokeMethod<void>(android);
        case ShieldOs.macos:
          await launchUrl(Uri.parse(macos));
        case ShieldOs.windows:
          await launchUrl(Uri.parse(windows));
        case ShieldOs.linux:
          await Process.start('gnome-control-center', [gnome], mode: ProcessStartMode.detached);
        case ShieldOs.ios || ShieldOs.web:
          break;
      }
    } catch (_) {
      // The help text names the setting, so a missing settings app is harmless.
    }
  }
}
