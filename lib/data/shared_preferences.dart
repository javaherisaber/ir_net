import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSharedPreferences {
  static Future<String?> get kerioIP async {
    return (await _preference).getString(_keyKerioIP);
  }

  static Future<void> setKerioIP(String value) async {
    (await _preference).setString(_keyKerioIP, value);
  }

  static Future<String?> get kerioUsername async {
    return (await _preference).getString(_keyKerioUsername);
  }

  static Future<void> setKerioUsername(String value) async {
    (await _preference).setString(_keyKerioUsername, value);
  }

  static Future<String?> get kerioPassword async {
    return (await _preference).getString(_keyKerioPassword);
  }

  static Future<void> setKerioPassword(String value) async {
    (await _preference).setString(_keyKerioPassword, value);
  }

  static Future<bool> get kerioPreferLan async =>
      (await _preference).getBool(_keyKerioPreferLan) ?? true;

  static Future<void> setKerioPreferLan(bool value) async {
    await (await _preference).setBool(_keyKerioPreferLan, value);
  }

  static Future<bool> get kerioAutoLogin async {
    return (await _preference).getBool(_keyKerioAutoLogin) ?? true;
  }

  static Future<void> setKerioAutoLogin(bool value) async {
    (await _preference).setBool(_keyKerioAutoLogin, value);
  }

  static Future<int> get kerioLowBalanceToastCount async {
    return (await _preference).getInt(_keyKerioLowBalanceToastCount) ?? 0;
  }

  static Future<void> setKerioLowBalanceToastCount(int value) async {
    (await _preference).setInt(_keyKerioLowBalanceToastCount, value);
  }

  static Future<String?> get kerioLowBalanceToastDate async {
    return (await _preference).getString(_keyKerioLowBalanceToastDate);
  }

  static Future<void> setKerioLowBalanceToastDate(String value) async {
    (await _preference).setString(_keyKerioLowBalanceToastDate, value);
  }

  static Future<bool> get showLeakInSysTray async {
    return (await _preference).getBool(_keyShowLeakInSysTray) ?? true;
  }

  static Future<void> setShowLeakInSysTray(bool value) async {
    (await _preference).setBool(_keyShowLeakInSysTray, value);
  }

  static Future<bool> get showCountryFlagInSysTray async {
    return (await _preference).getBool(_keyShowCountryFlagInSysTray) ?? false;
  }

  static Future<void> setShowCountryFlagInSysTray(bool value) async {
    (await _preference).setBool(_keyShowCountryFlagInSysTray, value);
  }

  static Future<bool> get isLeakPrePopulated async {
    return (await _preference).getBool(_keyIsLeakPrePopulated) ?? false;
  }

  static Future<void> setIsLeakPrePopulated(bool value) async {
    (await _preference).setBool(_keyIsLeakPrePopulated, value);
  }

  /// The monitored sites, stored joined by ";". Blank and repeated entries
  /// are dropped, so an emptied list reads back as no sites at all (a plain
  /// `''.split(';')` would give one blank site).
  static Future<List<String>> get leakChecklist async {
    return _splitLeakChecklist((await _preference).getString(_keyLeakCheckList));
  }

  static List<String> _splitLeakChecklist(String? stored) =>
      (stored ?? '').split(';').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet().toList();

  /// Adds one site. A value that is blank, holds the ";" separator or is
  /// already listed is ignored, so one entry can't become several.
  static Future<void> addToLeakChecklist(String value) async {
    value = value.trim();
    if (value.isEmpty || value.contains(';')) return;
    final checklist = await leakChecklist;
    if (checklist.contains(value)) return;
    checklist.add(value);
    await (await _preference).setString(_keyLeakCheckList, checklist.join(';'));
  }

  static Future<void> removeFromLeakChecklist(String value) async {
    final previousChecklist = await leakChecklist;
    previousChecklist.removeWhere((element) => element == value);
    await (await _preference).setString(_keyLeakCheckList, previousChecklist.join(';'));
  }

  /// Look for a newer IRNet release on GitHub (on by default).
  static Future<bool> get checkForUpdates async {
    return (await _preference).getBool(_keyCheckForUpdates) ?? true;
  }

  static Future<void> setCheckForUpdates(bool value) async {
    (await _preference).setBool(_keyCheckForUpdates, value);
  }

  /// The release whose banner the user closed; it stays hidden until a newer one.
  static Future<String?> get dismissedUpdate async {
    return (await _preference).getString(_keyDismissedUpdate);
  }

  static Future<void> setDismissedUpdate(String version) async {
    (await _preference).setString(_keyDismissedUpdate, version);
  }

  /// Desktop: disconnect the VPN and pause IRNet's checks while the computer
  /// sleeps, then pick both back up on wake.
  static Future<bool> get stopOnSleep async {
    return (await _preference).getBool(_keyStopOnSleep) ?? false;
  }

  static Future<void> setStopOnSleep(bool value) async {
    (await _preference).setBool(_keyStopOnSleep, value);
  }

  static Future<bool> get qualityMonitoring async {
    return (await _preference).getBool(_keyQualityMonitoring) ?? true;
  }

  static Future<void> setQualityMonitoring(bool value) async {
    (await _preference).setBool(_keyQualityMonitoring, value);
  }

  /// Seconds between the checks of the IP, the proxy and the monitored sites
  /// (Settings › Leak check interval): one of [leakCheckIntervals].
  static Future<int> get leakCheckInterval async {
    final seconds = (await _preference).getInt(_keyLeakCheckInterval);
    return leakCheckIntervals.contains(seconds) ? seconds! : defaultLeakCheckInterval;
  }

  static Future<void> setLeakCheckInterval(int value) async {
    (await _preference).setInt(_keyLeakCheckInterval, value);
  }

  static const leakCheckIntervals = [10, 20, 30, 60];
  static const defaultLeakCheckInterval = 20;

  /// Seconds between quality probes.
  static Future<int> get qualityInterval async {
    return (await _preference).getInt(_keyQualityInterval) ?? 2;
  }

  static Future<void> setQualityInterval(int value) async {
    (await _preference).setInt(_keyQualityInterval, value);
  }

  static Future<bool> get usageTracking async {
    return (await _preference).getBool(_keyUsageTracking) ?? true;
  }

  static Future<void> setUsageTracking(bool value) async {
    (await _preference).setBool(_keyUsageTracking, value);
  }

  /// Whether destination addresses may be looked up (country and owner via
  /// geojs.io, host names via reverse DNS).
  static Future<bool> get usageLookups async {
    return (await _preference).getBool(_keyUsageLookups) ?? true;
  }

  static Future<void> setUsageLookups(bool value) async {
    (await _preference).setBool(_keyUsageLookups, value);
  }

  /// Whether Data usage counts VPN transport in its totals: the Include /
  /// Exclude choice on its VPN note. Excluded unless chosen.
  static Future<bool> get usageIncludeVpnTransport async {
    return (await _preference).getBool(_keyUsageIncludeVpnTransport) ?? false;
  }

  static Future<void> setUsageIncludeVpnTransport(bool value) async {
    await (await _preference).setBool(_keyUsageIncludeVpnTransport, value);
  }

  /// Up to where the stored usage already matches the OS's own per-app
  /// record (milliseconds since epoch); null before the first sync.
  static Future<int?> get usageHistoryFrom async {
    return (await _preference).getInt(_keyUsageHistoryFrom);
  }

  static Future<void> setUsageHistoryFrom(int value) async {
    (await _preference).setInt(_keyUsageHistoryFrom, value);
  }

  /// The collector's `historyFormat` the stored usage was read with.
  static Future<int?> get usageHistoryFormat async {
    return (await _preference).getInt(_keyUsageHistoryFormat);
  }

  static Future<void> setUsageHistoryFormat(int value) async {
    (await _preference).setInt(_keyUsageHistoryFormat, value);
  }

  /// Finished speed tests, newest first (JSON list).
  static Future<String?> get speedTestHistory async {
    return (await _preference).getString(_keySpeedTestHistory);
  }

  static Future<void> setSpeedTestHistory(String value) async {
    await (await _preference).setString(_keySpeedTestHistory, value);
  }

  /// The server the user picked (JSON); null tests the lowest-ping one.
  static Future<String?> get speedTestServer async {
    return (await _preference).getString(_keySpeedTestServer);
  }

  static Future<void> setSpeedTestServer(String? value) async {
    final prefs = await _preference;
    value == null ? await prefs.remove(_keySpeedTestServer) : await prefs.setString(_keySpeedTestServer, value);
  }

  /// The last server list from speedtest.net (JSON), for when it can't load.
  static Future<String?> get speedTestServerList async {
    return (await _preference).getString(_keySpeedTestServerList);
  }

  static Future<void> setSpeedTestServerList(String value) async {
    await (await _preference).setString(_keySpeedTestServerList, value);
  }

  /// The device check's chosen devices, by name (audio device numbers
  /// change as devices come and go) and, for cameras, by id too.
  static Future<String?> callDevice(String kind) async {
    return (await _preference).getString('$_keyCallDevice.$kind');
  }

  static Future<void> setCallDevice(String kind, String? value) async {
    final prefs = await _preference;
    value == null
        ? await prefs.remove('$_keyCallDevice.$kind')
        : await prefs.setString('$_keyCallDevice.$kind', value);
  }

  /// Whether the device check opens the camera (it's on until turned off).
  static Future<bool> get callCameraOn async {
    return (await _preference).getBool(_keyCallCameraOn) ?? true;
  }

  static Future<void> setCallCameraOn(bool value) async {
    await (await _preference).setBool(_keyCallCameraOn, value);
  }

  /// Whether the camera preview is mirrored, like a call's self-view.
  static Future<bool?> get callMirror async {
    return (await _preference).getBool(_keyCallMirror);
  }

  static Future<void> setCallMirror(bool value) async {
    await (await _preference).setBool(_keyCallMirror, value);
  }

  /// Forgets the cached instance so tests can start from fresh mock values.
  @visibleForTesting
  static void resetCache() => __instance = null;

  static SharedPreferences? __instance;
  static Future<SharedPreferences> get _preference async {
    __instance ??= await SharedPreferences.getInstance();
    return __instance!;
  }

  static const _keyIsLeakPrePopulated = 'isLeakPrePopulated';
  static const _keyShowLeakInSysTray = 'showLeakInSysTray';
  static const _keyShowCountryFlagInSysTray = 'showCountryFlagInSysTray';
  static const _keyLeakCheckList = 'leakChecklist';
  static const _keyKerioIP = 'kerioIP';
  static const _keyKerioUsername = 'kerioUsername';
  static const _keyKerioPassword = 'kerioPassword';
  static const _keyKerioPreferLan = 'kerioPreferLan';
  static const _keyKerioAutoLogin = 'kerioAutoLogin';
  static const _keyKerioLowBalanceToastCount = 'kerioLowBalanceToastCount';
  static const _keyKerioLowBalanceToastDate = 'kerioLowBalanceToastDate';
  static const _keyQualityMonitoring = 'qualityMonitoring';
  static const _keyStopOnSleep = 'stopOnSleep';
  static const _keyCheckForUpdates = 'checkForUpdates';
  static const _keyDismissedUpdate = 'dismissedUpdate';
  static const _keyQualityInterval = 'qualityInterval';
  static const _keyLeakCheckInterval = 'leakCheckInterval';
  static const _keyUsageTracking = 'usageTracking';
  static const _keyUsageLookups = 'usageLookups';
  static const _keyUsageIncludeVpnTransport = 'usageIncludeVpnTransport';
  static const _keyUsageHistoryFrom = 'usageHistoryFrom';
  static const _keyUsageHistoryFormat = 'usageHistoryFormat';
  static const _keySpeedTestHistory = 'speedTestHistory';
  static const _keySpeedTestServer = 'speedTestServer';
  static const _keySpeedTestServerList = 'speedTestServerList';
  static const _keyCallDevice = 'callDevice';
  static const _keyCallCameraOn = 'callCameraOn';
  static const _keyCallMirror = 'callMirror';
}