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
    expect(service, contains('buildTun(false)'));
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
