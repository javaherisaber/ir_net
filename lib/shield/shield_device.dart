import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';

import 'shield_report.dart';
import 'shield_countries.dart';

class ShieldDevice {
  static const _android = MethodChannel('ir_net/shield_location');
  static const freshness = Duration(hours: 2);
  static const _timeout = Duration(seconds: 12);
  StreamSubscription<Position>? _subscription;
  Completer<DeviceFix?>? _pending;
  DeviceFix? _cached;
  DateTime? _cachedAt;
  int _generation = 0;
  bool _androidReading = false;

  bool get _isAndroid => !kIsWeb && Platform.isAndroid;
  bool get _isLinux => !kIsWeb && Platform.isLinux;

  Future<String?> timeZone() async {
    try {
      final id = (await FlutterTimezone.getLocalTimezone()).identifier;
      return id.isEmpty || id == 'Etc/Unknown' ? null : id;
    } catch (_) {
      return null;
    }
  }

  /// Called only from the user's location switch.
  Future<bool> requestPermission() async {
    try {
      if (_isAndroid) {
        return await _android.invokeMethod<bool>('requestPermission') ?? false;
      }
      // GeoClue asks for authorization when a client first requests a fix.
      if (_isLinux) return true;
      final p = await GeolocatorPlatform.instance.requestPermission();
      return p == LocationPermission.always || p == LocationPermission.whileInUse;
    } catch (_) {
      return false;
    }
  }

  DeviceFix? get cachedLocation {
    final at = _cachedAt;
    if (at == null) return null;
    final age = DateTime.now().difference(at);
    return age.isNegative || age >= freshness ? null : _cached;
  }

  Future<DeviceFix?> location() async {
    final generation = _generation;
    final cached = cachedLocation;
    if (cached != null) return cached;
    try {
      final boundaries = await rootBundle.load('assets/shield_countries.bin');
      if (generation != _generation) return null;
      if (_isAndroid) {
        _androidReading = true;
        final map = await _android.invokeMapMethod<String, dynamic>('read').timeout(_timeout);
        if (map == null || generation != _generation) return null;
        return _remember(map['lat'], map['lon'], map['accuracy'], map['time'], boundaries);
      }
      final geo = GeolocatorPlatform.instance;
      if (!await geo.isLocationServiceEnabled()) return null;
      if (!_isLinux) {
        final permission = await geo.checkPermission();
        if (permission != LocationPermission.always && permission != LocationPermission.whileInUse) {
          return null;
        }
      }
      if (generation != _generation) return null;
      final done = _pending = Completer<DeviceFix?>();
      final stream =
          geo.getPositionStream(locationSettings: const LocationSettings(accuracy: LocationAccuracy.low));
      _subscription = stream.listen((p) {
        if (generation != _generation || done.isCompleted) return;
        final fix =
            _remember(p.latitude, p.longitude, p.accuracy, p.timestamp.millisecondsSinceEpoch, boundaries);
        if (fix != null) done.complete(fix);
      }, onError: (Object _) {
        if (!done.isCompleted) done.complete(null);
      }, onDone: () {
        if (!done.isCompleted) done.complete(null);
      });
      return await done.future.timeout(_timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      if (generation == _generation) stop();
    }
  }

  DeviceFix? _remember(dynamic lat, dynamic lon, dynamic accuracy, dynamic time, ByteData boundaries) {
    if (lat is! num ||
        lon is! num ||
        accuracy is! num ||
        time is! num ||
        !lat.isFinite ||
        lat.abs() > 90 ||
        !lon.isFinite ||
        lon.abs() > 180 ||
        !accuracy.isFinite ||
        accuracy < 0 ||
        !time.isFinite) {
      return null;
    }
    final at = DateTime.fromMillisecondsSinceEpoch(time.toInt());
    final age = DateTime.now().difference(at);
    if (age.isNegative || age >= freshness) return null;
    _cachedAt = at;
    return _cached = (
      lat: lat.toDouble(),
      lon: lon.toDouble(),
      accuracyKm: accuracy / 1000,
      country: countryAt(boundaries, lat.toDouble(), lon.toDouble(), accuracy / 1000)
    );
  }

  void stop({bool forget = false}) {
    _generation++;
    if (_pending?.isCompleted == false) _pending!.complete(null);
    _pending = null;
    _subscription?.cancel();
    _subscription = null;
    if (_androidReading) {
      _androidReading = false;
      unawaited(_android.invokeMethod<void>('cancel').catchError((Object _) {}));
    }
    if (forget) {
      _cachedAt = null;
      _cached = null;
    }
  }
}
