import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// third_party/flutter_v2ray is a patched copy of the plugin (IRNET.md);
/// these guard the patches against an update that copies upstream over them.
void main() {
  test('tun2socks carries UDP (DNS) with a real SOCKS5 UDP ASSOCIATE', () {
    final service = File(
      'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/'
      'flutter_v2ray/v2ray/services/V2rayVPNService.java',
    ).readAsStringSync();
    // Xray v26.9+ doesn't listen for UDP on the SOCKS port, so the old relay
    // mode loses every DNS lookup in the tunnel.
    expect(service, contains('"--socks5-udp"'));
    expect(service, isNot(contains('"--enable-udprelay"')));
  });

  test('Xray TUN mode keeps no app out, so cloned apps are in the VPN', () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray/v2ray';
    final service = File('$dir/services/V2rayVPNService.java').readAsStringSync();
    expect(service, contains('startXrayTun'));
    expect(service, contains('buildTun(config, false)'));
    expect(service, contains('sockopt.put("interface"'));
    expect(File('$dir/utils/Utilities.java').readAsStringSync(), contains('XRAY_TUN = true'));
    expect(File('$dir/core/AppProcessFinder.java').existsSync(), isTrue);
    expect(File('$dir/core/V2rayCoreManager.java').readAsStringSync(), contains('restartLoop'));
  });

  test('only these apps: an allowed list, and no disallowed list beside it', () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray';
    final service = File('$dir/v2ray/services/V2rayVPNService.java').readAsStringSync();
    expect(service, contains('builder.addAllowedApplication(app)'));
    expect(service, contains('if (excludeApps && !onlyAllowed) {'));
    expect(service, contains('if (excludeApps && !onlyAllowed && v2rayConfig.BLOCKED_APPS != null)'));
    expect(File('$dir/FlutterV2rayPlugin.java').readAsStringSync(), contains('call.argument("allowed_apps")'));
    expect(File('third_party/flutter_v2ray/lib/flutter_v2ray_method_channel.dart').readAsStringSync(),
        contains('"allowed_apps": allowedApps'));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnTileService.kt').readAsStringSync(),
        contains('strings(record, "allowedApps")'));
  });

  test('a running VPN takes new settings in place, without its interface going away', () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray';
    final service = File('$dir/v2ray/services/V2rayVPNService.java').readAsStringSync();
    // The new interface first: closing the old one before leaves every app
    // outside the VPN in between.
    final build = service.substring(service.indexOf('private boolean buildTun('));
    final establish = build.indexOf('builder.establish()');
    expect(establish, greaterThan(0));
    expect(build.indexOf('closeQuietly(old)'), greaterThan(establish));
    expect(build.substring(0, establish), isNot(contains('.close()')));
    // And no teardown while one replaces the other.
    final swap = service.substring(service.indexOf('private boolean swapCore('), service.indexOf('private void reportGone('));
    expect(swap, contains('stopLoopForReplacement()'));
    expect(swap, isNot(contains('stopAllProcess')));
    expect(swap, isNot(contains('mInterface = null')));

    final coordinator = File('$dir/v2ray/V2rayConnectionCoordinator.java').readAsStringSync();
    final replace = coordinator.substring(
        coordinator.indexOf('public static void replace('), coordinator.indexOf('public static void stop('));
    expect(replace, isNot(contains('stopBothAndThen')));
    expect(replace, contains('requestedSignature = null'), reason: 'a normal start after it isn\'t a duplicate');
    final core = File('$dir/v2ray/core/V2rayCoreManager.java').readAsStringSync();
    expect(core, contains('putExtra("REQUEST"'));
    expect(core, contains('putExtra("REFUSED"'));
    // A change keeps the running session (patch 7): no new one is started
    // for it, and the VPN takes on the one it runs.
    expect(replace, isNot(contains('SESSION.start(')));
    expect(replace, contains('config.SESSION = SESSION.current()'));
    expect(service, contains('next.SESSION = previous.SESSION'));
    expect(File('$dir/FlutterV2rayPlugin.java').readAsStringSync(), contains('call.argument("replace")'));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnStatusStream.kt').readAsStringSync(),
        allOf(contains('getStringExtra("REQUEST")'), contains('getStringExtra("REFUSED")')));
  });

  test('tun2socks uses the plain SOCKS inbound, not the share entry after it', () {
    final utilities = File('third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/'
            'flutter_v2ray/v2ray/utils/Utilities.java')
        .readAsStringSync();
    expect(utilities, contains('!socksFound && !password'));
  });

  test('a VPN Android took away is reported as revoked, so IRNet leaves it off', () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray/v2ray';
    final service = File('$dir/services/V2rayVPNService.java').readAsStringSync();
    final onRevoke = service.substring(service.indexOf('public void onRevoke()'));
    expect(onRevoke.substring(0, onRevoke.indexOf('stopAllProcess()')), contains('stopRevoked = true'));
    final core = File('$dir/core/V2rayCoreManager.java').readAsStringSync();
    expect('putExtra("REVOKED", stopRevoked)'.allMatches(core), hasLength(2));
    expect(core, contains('stopRevoked = false'));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnStatusStream.kt').readAsStringSync(),
        contains('"revoked" to intent.getBooleanExtra("REVOKED", false)'));
  });

  test('a share over its phone\'s own hotspot: the VPN joins it, relays the share to it, and says when it can\'t',
      () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray/v2ray';
    expect(File('$dir/utils/ShareWifiNetwork.java').readAsStringSync(), contains('WifiNetworkSpecifier'));
    final relay = File('$dir/core/ShareWifiRelay.java').readAsStringSync();
    // The key lib/v2ray/share/share_config.dart marks the config with.
    expect(relay, contains('KEY = "irnetShareWifi"'));
    expect(relay, contains('.bindSocket('));
    // Android joins once per request: after a drop it takes a new one.
    expect(relay, contains('network.rejoin(LOST_GRACE_MS)'));
    // The outbound it carries goes to loopback, so no interface binding:
    // Xray TUN mode's placeholder on it lost every packet ("no such device").
    expect(relay, contains('sockopt.remove("interface")'));
    final core = File('$dir/core/V2rayCoreManager.java').readAsStringSync();
    expect(core, contains('json = startShareRelay(json);'));
    expect(core, contains('closeShareRelay();'));
    // Up isn't connected until the hotspot is joined.
    expect(core, contains('putExtra("JOINING", relay != null && !relay.joined())'));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnStatusStream.kt').readAsStringSync(),
        contains('"joining" to intent.getBooleanExtra("JOINING", false)'));
    expect('putExtra("STOP_ERROR", stopError)'.allMatches(core), hasLength(2));
    // Xray TUN mode binds outbounds to the phone's line: not the relayed one.
    expect(File('$dir/services/V2rayVPNService.java').readAsStringSync(), contains('ShareWifiRelay.relayedTag(config)'));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnStatusStream.kt').readAsStringSync(),
        contains('"stopError" to intent.getStringExtra("STOP_ERROR")'));
  });

  test('reports and stops name their session, so a switch\'s old VPN can\'t end the new one', () {
    // V2raySessionTest.kt covers the rules; this guards what feeds them.
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray/v2ray';
    final core = File('$dir/core/V2rayCoreManager.java').readAsStringSync();
    expect(RegExp(r'putExtra\("SESSION", (session|id)\)').allMatches(core), hasLength(2));
    // Only through endSession, which checks whose core it is.
    expect(core, contains('private void stopCore()'));
    for (final service in ['V2rayVPNService', 'V2rayProxyOnlyService']) {
      final source = File('$dir/services/$service.java').readAsStringSync();
      expect(source, contains('beginSession($service.this, configToStart.SESSION)'));
      expect(source, contains('endSession($service.this)'));
      expect(source, contains('stopUpTo(intent.getLongExtra(V2rayConnectionCoordinator.EXTRA_SESSION'));
    }
    final coordinator = File('$dir/V2rayConnectionCoordinator.java').readAsStringSync();
    expect(coordinator, contains('config.SESSION = session;'));
    expect(coordinator, contains('request.putExtra(EXTRA_SESSION, SESSION.over());'));
    // A stop's late clean-up leaves a VPN started since alone.
    expect(coordinator, contains('if (command == commands) {'));
    // Everyone who listens drops the old session's reports.
    for (final listener in [
      '$dir/V2rayController.java',
      '$dir/V2rayReceiver.java',
      'android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnStatusStream.kt',
    ]) {
      expect(File(listener).readAsStringSync(), contains('V2rayConnectionCoordinator.acceptsStatus(intent)'));
    }
  });

  test('a stop right after a start finds the VPN it has to take down', () {
    const dir = 'third_party/flutter_v2ray/android/src/main/java/com/github/blueboytm/flutter_v2ray/v2ray';
    // As checked out: Windows has CRLF line ends, which the search for a
    // call at the end of a line below must not depend on.
    final service = File('$dir/services/V2rayVPNService.java').readAsStringSync().replaceAll('\r\n', '\n');
    // What a stop closes is made under the lock the stop takes, after
    // asking whether it has come already. Made outside it, the VPN stayed
    // up with nothing behind it, and no later stop took it down.
    for (final made in ['builder.establish();', 'startedProcess = pb.start();', 'watchUnderlyingNetwork();\n']) {
      final at = service.indexOf(made);
      expect(at, isNonNegative, reason: made);
      final lock = service.lastIndexOf('synchronized (this) {', at);
      expect(lock, isNonNegative, reason: made);
      expect(service.substring(lock, at), contains('if (isStopped('), reason: made);
    }
    expect(service, contains('private synchronized void stopAllProcess()'));
    // A failed start closes it too: with the VPN up, Android keeps a service
    // that only calls stopSelf().
    expect('stopSelf();'.allMatches(service), hasLength(1));
  });

  test('a killed VPN process is found by its name, and only a kill ends it while it runs', () {
    // VpnProcess.kt looks for the process by name, and takes a process that
    // ended while still a foreground service for a killed one.
    final manifest = File('third_party/flutter_v2ray/android/src/main/AndroidManifest.xml').readAsStringSync();
    expect('android:process=":RunSoLibV2RayDaemon"'.allMatches(manifest), hasLength(2));
    expect(File('android/app/src/main/kotlin/com/buildtoapp/ir_net/VpnProcess.kt').readAsStringSync(),
        contains('SUFFIX = ":RunSoLibV2RayDaemon"'));
    final sources = Directory('third_party/flutter_v2ray/android/src/main/java')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.java'))
        .map((f) => f.readAsStringSync());
    for (final source in sources) {
      expect(source, isNot(contains('killProcess(')));
      expect(source, isNot(contains('System.exit(')));
    }
  });
}
