import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/utils/update_checker.dart';

void main() {
  test('versions compare by their numbers, not as text', () {
    expect(UpdateChecker.isNewer('1.7.0', '1.6.0'), isTrue);
    expect(UpdateChecker.isNewer('v1.10.0', '1.9.2+13'), isTrue);
    expect(UpdateChecker.isNewer('1.6.1', '1.6'), isTrue);
    expect(UpdateChecker.isNewer('1.6.0', '1.6.0+13'), isFalse, reason: 'the build number doesn\'t count');
    expect(UpdateChecker.isNewer('1.5.9', '1.6.0'), isFalse);
    expect(UpdateChecker.isNewer('1.7.0', '1.7.0-beta'), isTrue, reason: 'a release beats its pre-release');
    expect(UpdateChecker.isNewer('1.7.0-beta', '1.7.0'), isFalse);
  });

  group('the latest GitHub release', () {
    late Map<String, dynamic> release;
    late int status;
    final requests = <http.Request>[];

    UpdateChecker checker() => UpdateChecker(
          client: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode(release), status, headers: {'content-type': 'application/json'});
          }),
        );

    setUp(() {
      requests.clear();
      status = 200;
      release = {
        'tag_name': '1.7.0',
        'name': '1.7.0',
        'html_url': 'https://github.com/javaherisaber/ir_net/releases/tag/1.7.0',
        'draft': false,
        'prerelease': false,
      };
    });

    test('a newer release comes back with its page', () async {
      final info = await checker().newerThan('1.6.0');
      expect(info!.version, '1.7.0');
      expect(info.url, 'https://github.com/javaherisaber/ir_net/releases/tag/1.7.0');
      expect(requests.single.url.toString(), 'https://api.github.com/repos/javaherisaber/ir_net/releases/latest');
      expect(requests.single.headers['User-Agent'], 'IRNet', reason: 'GitHub requires one');
    });

    test('nothing when up to date, or when the newest is a pre-release', () async {
      expect(await checker().newerThan('1.7.0'), isNull);
      release['prerelease'] = true;
      expect(await checker().newerThan('1.6.0'), isNull);
    });

    test('a link that isn\'t GitHub\'s falls back to the releases page', () async {
      release['html_url'] = 'https://example.com/fake';
      expect((await checker().newerThan('1.6.0'))!.url, UpdateChecker.releasesPage);
    });

    test('a refusal (e.g. rate limit) is an error, not "up to date"', () async {
      status = 403;
      release = {'message': 'API rate limit exceeded'};
      expect(checker().newerThan('1.6.0'), throwsA(isA<http.ClientException>()));
    });

    test('the release files come with their size and SHA-256', () async {
      final hash = 'ab' * 32;
      release['assets'] = [
        {
          'name': 'IRNet_windows_setup_2.4.0.exe',
          'browser_download_url': 'https://github.com/javaherisaber/ir_net/releases/download/2.4.0/IRNet_windows_setup_2.4.0.exe',
          'size': 1234,
          'digest': 'sha256:${hash.toUpperCase()}',
        },
        {'name': 'no link', 'browser_download_url': 'http://example.com/x.exe'},
        {'name': 'IRNet_android_setup_2.4.0.apk', 'browser_download_url': 'https://github.com/a.apk', 'digest': 'md5:00'},
        'junk',
      ];
      final assets = (await checker().newerThan('1.6.0'))!.assets;
      expect(assets.map((a) => a.name), ['IRNet_windows_setup_2.4.0.exe', 'IRNet_android_setup_2.4.0.apk']);
      expect(assets.first.size, 1234);
      expect(assets.first.sha256, hash);
      expect(assets.last.sha256, isNull, reason: 'only a sha256 digest can be checked');
      expect(assets.last.size, 0);
    });
  });

  group('the installer for this platform', () {
    UpdateAsset file(String name) => UpdateAsset(name: name, url: 'https://github.com/x/$name');
    String? pick(List<String> names, String os, [String arch = 'x64']) =>
        UpdateChecker.assetFor([for (final n in names) file(n)], os: os, arch: arch)?.name;

    // What the releases have shipped over the years.
    const v240 = ['IRNet_android_setup_2.4.0.apk', 'IRNet_macos_setup_2.4.0.dmg', 'IRNet_windows_setup_2.4.0.exe'];
    const v160 = ['IRNet_windows_setup_1.6.0.exe', 'IRNet_linux_setup_1.6.0.deb'];
    const v150 = ['IRNet_windows_1.5.0.exe', 'IRNet_linux_1.5.0.deb'];
    const v141 = ['IRNet_windows_setup.exe'];

    test('each platform gets its own file type, whatever the naming of the time', () {
      expect(pick(v240, 'windows'), 'IRNet_windows_setup_2.4.0.exe');
      expect(pick(v240, 'macos', 'arm64'), 'IRNet_macos_setup_2.4.0.dmg');
      expect(pick(v240, 'android', 'arm64'), 'IRNet_android_setup_2.4.0.apk');
      expect(pick(v160, 'linux'), 'IRNet_linux_setup_1.6.0.deb');
      expect(pick(v150, 'windows'), 'IRNet_windows_1.5.0.exe');
      expect(pick(v150, 'linux'), 'IRNet_linux_1.5.0.deb');
      expect(pick(v141, 'windows'), 'IRNet_windows_setup.exe');
    });

    test('no file for this platform means none (the banner links to the page)', () {
      expect(pick(v240, 'linux'), isNull, reason: '2.4.0 shipped no .deb');
      expect(pick(v240, 'ios', 'arm64'), isNull);
      expect(pick(['IRNet_windows_setup_2.4.0.zip'], 'windows'), isNull, reason: 'not an installer');
      expect(pick(['IRNet_linux_setup_2.4.0.exe'], 'windows'), isNull, reason: 'names another platform');
      expect(pick(v160, 'linux', 'arm64'), isNull, reason: 'an unmarked .deb is x64');
    });

    test('a file built for one CPU only goes to that CPU', () {
      const split = [
        'IRNet_android_arm64-v8a_2.5.0.apk',
        'IRNet_android_armeabi-v7a_2.5.0.apk',
        'IRNet_android_2.5.0.apk',
        'IRNet_linux_amd64_2.5.0.deb',
        'IRNet_linux_aarch64_2.5.0.deb',
        'IRNet_macos_2.5.0.zip',
        'IRNet_mac_2.5.0.dmg',
      ];
      expect(pick(split, 'android', 'arm64'), 'IRNet_android_arm64-v8a_2.5.0.apk');
      expect(pick(split, 'android', 'arm'), 'IRNet_android_armeabi-v7a_2.5.0.apk');
      expect(pick(split, 'android', 'x64'), 'IRNet_android_2.5.0.apk', reason: 'the universal APK');
      expect(pick(split, 'linux', 'x64'), 'IRNet_linux_amd64_2.5.0.deb');
      expect(pick(split, 'linux', 'arm64'), 'IRNet_linux_aarch64_2.5.0.deb');
      expect(pick(split, 'macos', 'x64'), 'IRNet_mac_2.5.0.dmg', reason: 'a dmg before a zip');
      expect(pick(['IRNet_windows_setup_2.4.0.exe'], 'windows', 'arm64'), 'IRNet_windows_setup_2.4.0.exe',
          reason: 'Windows on Arm runs the x64 installer');
      expect(pick(['IRNet_windows_x86_setup.exe'], 'windows', 'x64'), isNull);
      expect(pick(['IRNet_windows_x64_setup.exe'], 'windows', 'arm64'), 'IRNet_windows_x64_setup.exe',
          reason: 'an x64-named setup runs on Windows on Arm too');
      expect(pick(['IRNet_windows_x64_setup.exe', 'IRNet_windows_arm64_setup.exe'], 'windows', 'arm64'),
          'IRNet_windows_arm64_setup.exe');
      expect(pick(['IRNet_windows_setup_2.5.0.msi'], 'windows'), isNull, reason: 'only the Inno setup runs');
    });
  });
}
