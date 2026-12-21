import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'update_checker.dart';

/// The platform word release files use ("windows", "macos", "linux",
/// "android"), or null where IRNet can't install itself (iOS).
String? get updateOs {
  if (Platform.isWindows) return 'windows';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isLinux) return 'linux';
  if (Platform.isAndroid) return 'android';
  return null;
}

/// This build's CPU: "x64", "arm64", "arm" or "ia32".
String get updateArch {
  final abi = Abi.current().toString(); // "windows_x64"
  return abi.substring(abi.indexOf('_') + 1);
}

/// Downloads one release file, checks it against the size and SHA-256
/// GitHub lists for it, and returns its path. A file already downloaded
/// and still matching is reused (Android asks for the "install apps"
/// permission between two taps).
class UpdateDownload {
  UpdateDownload({required this.client, required this.asset, this.directory});

  final http.Client client;
  final UpdateAsset asset;

  /// Where to save; by default Downloads on macOS and Linux (the package
  /// installer may not see the app's temp folder), else the temp folder
  /// (Android's cache/updates/ is shared with the installer).
  final String? directory;

  /// No bytes for this long fails the download.
  static const stallTimeout = Duration(seconds: 60);

  Completer<void>? _done;
  bool _cancelled = false;

  /// Whether [cancel] was called.
  bool get cancelled => _cancelled;

  Future<String> start({void Function(int received, int total)? onProgress}) async {
    final dir = Directory(directory ?? await _defaultDirectory());
    await dir.create(recursive: true);
    final file = File('${dir.path}${Platform.pathSeparator}${_safeName(asset.name)}');
    if (await _matches(file)) return file.path;
    _check();

    final request = http.Request('GET', Uri.parse(asset.url))
      ..headers['User-Agent'] = 'IRNet'
      ..headers['Accept'] = 'application/octet-stream';
    final response = await client.send(request).timeout(const Duration(seconds: 30));
    _check();
    if (response.statusCode != 200) throw http.ClientException('GitHub answered ${response.statusCode}');
    final total = asset.size > 0 ? asset.size : (response.contentLength ?? 0);

    final part = File('${file.path}.part');
    final sink = part.openWrite();
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    var received = 0;
    final done = _done = Completer<void>();
    Timer? stall;
    void watch() {
      stall?.cancel();
      stall = Timer(stallTimeout, () {
        if (!done.isCompleted) done.completeError(TimeoutException('The download stalled'));
      });
    }

    watch();
    final subscription = response.stream.listen(
      (chunk) {
        sink.add(chunk);
        hasher.add(chunk);
        received += chunk.length;
        watch();
        if (asset.size > 0 && received > asset.size && !done.isCompleted) {
          done.completeError(const UpdateVerifyException('The file is bigger than GitHub said'));
        }
        onProgress?.call(received, total);
      },
      onError: (Object e) {
        if (!done.isCompleted) done.completeError(e);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    try {
      await done.future;
    } catch (_) {
      stall?.cancel();
      unawaited(subscription.cancel());
      await sink.close().catchError((_) {});
      await _delete(part);
      rethrow;
    }
    stall?.cancel();
    await sink.close();
    hasher.close();
    _done = null;

    try {
      _verify(received, digest.value);
    } catch (_) {
      await _delete(part);
      rethrow;
    }
    await _delete(file);
    return (await part.rename(file.path)).path;
  }

  /// Stops the download (closing [client]); [start] then throws
  /// [UpdateCancelled], or the client's error if it was still connecting.
  void cancel() {
    _cancelled = true;
    client.close();
    final done = _done;
    if (done != null && !done.isCompleted) done.completeError(const UpdateCancelled());
  }

  void _check() {
    if (_cancelled) throw const UpdateCancelled();
  }

  void _verify(int size, Digest? digest) {
    if (asset.size > 0 && size != asset.size) {
      throw UpdateVerifyException('Got $size bytes, GitHub listed ${asset.size}');
    }
    if (asset.sha256 != null && '$digest' != asset.sha256) {
      throw const UpdateVerifyException("The file's SHA-256 doesn't match GitHub's");
    }
  }

  Future<bool> _matches(File file) async {
    if (asset.sha256 == null && asset.size <= 0) return false;
    try {
      if (!await file.exists()) return false;
      final length = await file.length();
      if (asset.size > 0 && length != asset.size) return false;
      if (asset.sha256 != null && '${await sha256.bind(file.openRead()).first}' != asset.sha256) return false;
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _delete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static String _safeName(String name) {
    final clean = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return clean.startsWith('.') || clean.isEmpty ? 'IRNet_update$clean' : clean;
  }

  static Future<String> _defaultDirectory() async {
    if (Platform.isMacOS || Platform.isLinux) {
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) return downloads.path;
      } catch (_) {}
    }
    final temp = await getTemporaryDirectory();
    return '${temp.path}${Platform.pathSeparator}updates';
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

const _channel = MethodChannel('ir_net/update');

/// Arguments for the Inno Setup installer: progress only (no wizard pages),
/// closes what still holds IRNet's files, never reboots; /AUTOUPDATE=1 makes
/// the installer start IRNet again when it's done (inno/*.iss).
const windowsInstallerArgs = ['/SILENT', '/SUPPRESSMSGBOXES', '/CLOSEAPPLICATIONS', '/NORESTART', '/AUTOUPDATE=1'];

/// Starts the downloaded installer at [path]. On [UpdateLaunch.quit] the
/// caller exits IRNet so the installer can replace its files.
Future<UpdateLaunch> launchUpdate(String path) async {
  if (Platform.isWindows) {
    // Setup asks for administrator rights itself (UAC).
    await Process.start(path, windowsInstallerArgs, mode: ProcessStartMode.detached);
    return UpdateLaunch.quit;
  }
  if (Platform.isAndroid) {
    final answer = await _channel.invokeMethod<String>('installApk', {'path': path});
    return answer == 'permission' ? UpdateLaunch.needsPermission : UpdateLaunch.opened;
  }
  if (Platform.isMacOS) {
    // Mounts the disk image and shows it in Finder (a zip opens in Archive Utility).
    if (await _run('/usr/bin/open', [path])) return UpdateLaunch.opened;
    if (await _run('/usr/bin/open', ['-R', path])) return UpdateLaunch.shown;
    throw ProcessException('open', [path], 'Finder could not open the file');
  }
  if (Platform.isLinux) {
    // The desktop's package installer (Software, App Center, GDebi …).
    if (await _run('xdg-open', [path])) return UpdateLaunch.opened;
    if (await _run('xdg-open', [File(path).parent.path])) return UpdateLaunch.shown;
    throw ProcessException('xdg-open', [path], 'No app opens .deb files');
  }
  throw UnsupportedError('Updates are installed from the release page here');
}

/// Whether [executable] ran and succeeded. Some openers keep running while
/// the opened app is up, so a run still going after a few seconds counts.
Future<bool> _run(String executable, List<String> arguments) async {
  try {
    final process = await Process.start(executable, arguments);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final code = await process.exitCode.timeout(const Duration(seconds: 8), onTimeout: () => 0);
    return code == 0;
  } on ProcessException {
    return false;
  }
}
