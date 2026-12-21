import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/utils/update_checker.dart';
import 'package:ir_net/utils/update_installer_native.dart';

void main() {
  late Directory dir;
  final body = List<int>.generate(300000, (i) => i % 251);
  final hash = '${sha256.convert(body)}';

  setUp(() => dir = Directory.systemTemp.createTempSync('irnet_update_'));
  tearDown(() => dir.deleteSync(recursive: true));

  UpdateAsset asset({int? size, String? sha}) => UpdateAsset(
        name: 'IRNet_windows_setup_2.5.0.exe',
        url: 'https://github.com/javaherisaber/ir_net/releases/download/2.5.0/IRNet_windows_setup_2.5.0.exe',
        size: size ?? body.length,
        sha256: sha,
      );

  /// Sends [bytes] in 10 KB chunks; counts the requests.
  var requests = 0;
  http.Client server(List<int> bytes, {int status = 200}) => MockClient.streaming((request, _) async {
        requests++;
        Stream<List<int>> chunks() async* {
          for (var i = 0; i < bytes.length; i += 10000) {
            await Future<void>.delayed(Duration.zero);
            yield bytes.sublist(i, i + 10000 > bytes.length ? bytes.length : i + 10000);
          }
        }

        return http.StreamedResponse(chunks(), status, contentLength: bytes.length);
      });

  setUp(() => requests = 0);

  test('a download matching GitHub\'s SHA-256 is saved, with progress', () async {
    final progress = <int>[];
    final path = await UpdateDownload(client: server(body), asset: asset(sha: hash), directory: dir.path)
        .start(onProgress: (received, total) {
      expect(total, body.length);
      progress.add(received);
    });
    expect(File(path).readAsBytesSync(), body);
    expect(path, endsWith('IRNet_windows_setup_2.5.0.exe'));
    expect(progress.last, body.length);
    expect(progress.length, greaterThan(10));
    expect(File('$path.part').existsSync(), isFalse);

    // Asked again (e.g. after Android's "install apps" permission), the file is reused.
    await UpdateDownload(client: server(body), asset: asset(sha: hash), directory: dir.path).start();
    expect(requests, 1);
  });

  test('a damaged download is thrown away', () async {
    final bad = [...body]..[1000] ^= 1;
    await expectLater(
      UpdateDownload(client: server(bad), asset: asset(sha: hash), directory: dir.path).start(),
      throwsA(isA<UpdateVerifyException>()),
    );
    expect(dir.listSync(), isEmpty);
  });

  test('without a SHA-256 the size is checked', () async {
    await expectLater(
      UpdateDownload(client: server(body.sublist(5)), asset: asset(), directory: dir.path).start(),
      throwsA(isA<UpdateVerifyException>()),
    );
    await expectLater(
      UpdateDownload(client: server(body), asset: asset(size: 1000), directory: dir.path).start(),
      throwsA(isA<UpdateVerifyException>()),
      reason: 'more bytes than GitHub listed',
    );
    expect(dir.listSync(), isEmpty);
    final path = await UpdateDownload(client: server(body), asset: asset(), directory: dir.path).start();
    expect(File(path).lengthSync(), body.length);
  });

  test('an error page isn\'t saved as the installer', () async {
    await expectLater(
      UpdateDownload(client: server([1, 2, 3], status: 404), asset: asset(), directory: dir.path).start(),
      throwsA(isA<http.ClientException>()),
    );
    expect(dir.listSync(), isEmpty);
  });

  test('cancel stops the download and leaves nothing behind', () async {
    final download = UpdateDownload(client: server(body), asset: asset(sha: hash), directory: dir.path);
    final done = download.start(onProgress: (received, _) {
      if (received >= 50000) download.cancel();
    });
    await expectLater(done, throwsA(isA<UpdateCancelled>()));
    expect(download.cancelled, isTrue);
    expect(dir.listSync(), isEmpty);
  });

  test('the Windows installer runs quietly, closes IRNet and starts it again', () {
    expect(windowsInstallerArgs, containsAll(['/SILENT', '/CLOSEAPPLICATIONS', '/NORESTART', '/AUTOUPDATE=1']));
    final script = File('inno/Inno installer script.iss').readAsStringSync();
    expect(script, contains("{param:AUTOUPDATE|0}"), reason: 'the setup must know /AUTOUPDATE=1');
    expect(script, contains('Check: IsAutoUpdate'));
  });

  test('this build names its platform and CPU the way release files do', () {
    expect(updateOs, Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux'));
    expect(updateArch, isIn(['x64', 'arm64', 'arm', 'ia32', 'riscv64']));
  });
}
