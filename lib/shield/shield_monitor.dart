import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'shield_device.dart';
import 'shield_probe.dart';
import 'shield_report.dart';

class ShieldMonitor extends ChangeNotifier {
  ShieldMonitor(
      {required this.route,
      required this.routeChanges,
      this.makeProbe = ShieldProbe.new,
      this.onExposure,
      this.monitorInBackground = false,
      ShieldDevice? device,
      DateTime Function()? clock})
      : device = device ?? ShieldDevice(),
        now = clock ?? DateTime.now;

  final ShieldRoute? Function() route;
  final Stream<Object?> Function() routeChanges;
  final ShieldProbe Function() makeProbe;
  final void Function(int count)? onExposure;
  final bool monitorInBackground;
  final ShieldDevice device;
  final DateTime Function() now;

  static const interval = Duration(minutes: 15);
  static const minSpacing = Duration(minutes: 1);
  static const _enabledKey = 'shield.enabled';
  static const _locationKey = 'shield.location';
  static const _historyKey = 'shield.vpnHistory.v2';
  SharedPreferences? _prefs;
  Future<void>? _init;
  StreamSubscription<Object?>? _routes;
  CountryHistory _history = CountryHistory();
  (String, String)? _lastHint;
  final _alertedPaths = <String>{};
  Set<String> _prior = {}, _priorDns = {};
  DateTime? _priorAt, _lastStarted;
  Timer? _timer;
  ShieldProbe? _active;
  int _revision = 0;
  bool _closed = false;
  bool _sleeping = false;
  bool _background = false;
  bool _online = true;
  bool enabled = false;
  bool useLocation = false;
  bool requestingLocation = false;
  String? locationMessage;
  ShieldReport? report;
  bool get checking => _active != null;
  bool get ready => _prefs != null;
  bool get _canRun => enabled && !_closed && !_sleeping && (!_background || monitorInBackground) && _online;
  bool get canCheckNow => _canRun && !checking && route() != null;

  String get status {
    if (!enabled) return 'Off';
    if (!_online) return 'Offline';
    if (_sleeping || _background && !monitorInBackground) return 'Paused';
    return report?.level ?? (checking ? 'Checking…' : 'Waiting for a check');
  }

  Future<void> initialize() => _init ??= _load();

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (_closed) return;
    _prefs = prefs;
    enabled = prefs.getBool(_enabledKey) ?? false;
    useLocation = prefs.getBool(_locationKey) ?? false;
    // The old counter mixed direct and VPN observations. Its timestamps
    // contain no route information from which to rebuild a VPN-only count.
    if (prefs.containsKey('shield.countries')) await prefs.remove('shield.countries');
    if (_closed) return;
    if (enabled) {
      _history = CountryHistory(prefs.getString(_historyKey));
      _start();
    }
    notifyListeners();
  }

  void _start() {
    if (_canRun) _record(route()?.vpn, now());
    _routes = routeChanges().listen((_) => networkChanged());
    _schedule(Duration.zero);
  }

  Future<void> setEnabled(bool value) async {
    await initialize();
    if (_closed || value == enabled) return;
    _enableSession++;
    enabled = value;
    if (value) {
      _start();
    } else {
      _cancel();
      _routes?.cancel();
      _routes = null;
      _history = CountryHistory();
      _prior = {};
      _priorDns = {};
      _priorAt = null;
      _lastStarted = null;
      _lastHint = null;
      _lastSavedAt = null;
      _alertedPaths.clear();
      locationMessage = null;
      useLocation = false;
      device.stop(forget: true);
    }
    notifyListeners();
    await Future.wait([
      _prefs!.setBool(_enabledKey, value),
      if (!value) ...[_prefs!.remove(_historyKey), _prefs!.remove(_locationKey)],
    ]);
  }

  Future<void> setLocation(bool value) async {
    if (!enabled || requestingLocation || value == useLocation) return;
    if (value) {
      final revision = _enableSession;
      requestingLocation = true;
      notifyListeners();
      final allowed = await device.requestPermission();
      requestingLocation = false;
      if (_closed || !enabled || revision != _enableSession) {
        if (!_closed) notifyListeners();
        return;
      }
      locationMessage = allowed ? null : 'Allow location in device settings to include this check.';
      if (!allowed) {
        notifyListeners();
        return;
      }
    }
    useLocation = value;
    device.stop(forget: true);
    _cancel();
    _schedule(Duration.zero);
    notifyListeners();
    await _prefs!.setBool(_locationKey, value);
  }

  int _enableSession = 0;
  void _cancel() {
    _revision++;
    _timer?.cancel();
    _timer = null;
    _active?.close();
    _active = null;
    device.stop();
    report = null;
  }

  void networkChanged() {
    if (!enabled || _closed) return;
    _cancel();
    _lastHint = null;
    if (_canRun) _record(route()?.vpn, now());
    _schedule(_recheckDelay);
    notifyListeners();
  }

  Duration get _recheckDelay {
    const settle = Duration(seconds: 2);
    final last = _lastStarted;
    if (last == null) return settle;
    final remaining = minSpacing - now().difference(last);
    return remaining > settle && remaining <= minSpacing ? remaining : settle;
  }

  /// Tag the existing IP lookup at dispatch, only if it uses the active core.
  /// A delayed answer (including Android's cached answers) must still match
  /// that VPN session before it can enter history. Never include proxy auth.
  String? lookupTokenFor(String? proxy) {
    if (!_canRun || proxy == null) return null;
    final path = route();
    final vpn = path?.vpn;
    if (vpn == null || proxy != path?.proxy) return null;
    return '${vpn.profileId}:${vpn.activeId ?? ''}:${vpn.since?.microsecondsSinceEpoch}:$_revision';
  }

  void onPublicIp(String? ip, String? country, {required String? token}) {
    if (!_canRun || ip == null || ip.isEmpty || !CountryHistory.validCountry(country)) return;
    final path = route();
    if (path?.vpn == null || path?.proxy == null) return;
    if (token == null) {
      // System-path results can arrive after a direct connection ends, or
      // belong to a bypass rule. Confirm a new country through the core.
      if (checking) return;
      final hint = (ip, country!);
      if (hint != _lastHint && _history.last != null && country != _history.last) {
        _schedule(_recheckDelay);
      }
      _lastHint = hint;
      return;
    }
    if (token != lookupTokenFor(path!.proxy)) return;
    final previous = _history.last;
    _record(path.vpn, now(), ip: ip, country: country);
    if (previous != null && previous != _history.last) networkChanged();
  }

  void _record(ShieldVpn? vpn, DateTime time, {String? ip, String? country}) {
    final changed = _history.observe(vpn, time, ip: ip, country: country);
    final last = _lastSavedAt;
    if (changed ||
        (vpn != null &&
            (last == null || time.isBefore(last) || time.difference(last) >= const Duration(hours: 1)))) {
      _lastSavedAt = time;
      unawaited(_prefs!.setString(_historyKey, _history.encoded));
    }
  }

  DateTime? _lastSavedAt;

  void setOnline(bool online) {
    final changed = _online != online;
    _online = online;
    if (changed) networkChanged();
  }

  void setSleeping(bool value) {
    if (_sleeping == value) return;
    _sleeping = value;
    networkChanged();
  }

  void setBackground(bool value) {
    if (_background == value) return;
    _background = value;
    if (monitorInBackground) {
      // Android can run in its existing foreground process. Never start a
      // location sensor while the app is in the background or wake the OS.
      if (value && enabled) device.stop();
    } else {
      networkChanged();
    }
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    if (_canRun) _timer = Timer(delay, checkNow);
  }

  Future<void> checkNow() async {
    if (!_canRun || checking) return;
    final path = route();
    if (path == null) {
      // The core is switching or the kill switch has cut connectivity.
      _schedule(interval);
      return;
    }
    _timer?.cancel();
    _timer = null;
    final revision = _revision;
    _lastStarted = now();
    final probe = _active = makeProbe();
    notifyListeners();
    try {
      final (sample, zone, fix) = await (
        probe.measure(path).timeout(const Duration(seconds: 9), onTimeout: () => const ShieldSample()),
        device.timeZone().timeout(const Duration(seconds: 3), onTimeout: () => null),
        useLocation && !_background
            ? device.location().timeout(const Duration(seconds: 14), onTimeout: () => null)
            : Future<DeviceFix?>.value(useLocation ? device.cachedLocation : null),
      ).wait;
      if (revision != _revision || !_canRun || path != route()) return;
      final time = now();
      final country = sample.exit?.country;
      _record(path.vpn, time, ip: path.proxy == null ? null : sample.exit?.ip, country: country);
      if (path.mode == null && path.proxy == null && sample.exit != null) {
        _prior = {if (sample.ipv4 != null) sample.ipv4!.ip, if (sample.ipv6 != null) sample.ipv6!.ip};
        _priorDns = sample.exitDns;
        _priorAt = time;
      }
      final fresh = _priorAt != null && time.difference(_priorAt!) < const Duration(hours: 6);
      report = assessShield(
          route: path,
          sample: sample,
          history: _history,
          now: time,
          deviceZone: zone,
          fix: fix,
          priorAddresses: fresh ? _prior : {},
          priorDns: fresh ? _priorDns : {});
      final current = report!;
      bool newlyExposed = false;
      if (path.mode == null) _alertedPaths.clear();
      for (final p in current.protocols) {
        if (p.finding == ShieldFinding.exposed) {
          if (_alertedPaths.add(p.name)) newlyExposed = true;
        } else if (p.finding == ShieldFinding.match) {
          _alertedPaths.remove(p.name);
        }
      }
      if (newlyExposed) onExposure?.call(current.leaks);
    } finally {
      probe.close();
      if (revision == _revision && !_closed) {
        device.stop();
        _active = null;
        _schedule(interval);
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _closed = true;
    _routes?.cancel();
    _cancel();
    device.stop(forget: true);
    super.dispose();
  }
}
