import 'dart:convert';

import 'package:http/http.dart' as http;

/// One downloadable file of a release ("IRNet_windows_setup_2.4.0.exe").
class UpdateAsset {
  const UpdateAsset({required this.name, required this.url, this.size = 0, this.sha256});

  final String name;

  /// GitHub's browser_download_url.
  final String url;

  /// Bytes; 0 when GitHub didn't say.
  final int size;

  /// Lower-case hex, from GitHub's "digest" ("sha256:…") when it gives one.
  final String? sha256;

  /// Null for an entry without a name or an https download link.
  static UpdateAsset? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = '${json['name'] ?? ''}'.trim();
    final url = '${json['browser_download_url'] ?? ''}';
    if (name.isEmpty || !url.startsWith('https://')) return null;
    final size = json['size'];
    final digest = '${json['digest'] ?? ''}'.trim().toLowerCase();
    final hash = digest.startsWith('sha256:') ? digest.substring(7) : null;
    return UpdateAsset(
      name: name,
      url: url,
      size: size is int && size > 0 ? size : 0,
      sha256: hash != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ? hash : null,
    );
  }
}

/// A newer IRNet release on GitHub.
class UpdateInfo {
  const UpdateInfo({required this.version, required this.url, this.name, this.assets = const []});

  /// "1.7.0" (a leading "v" removed).
  final String version;

  /// The release page, where the downloads are.
  final String url;
  final String? name;

  /// The release's files (installers for each platform).
  final List<UpdateAsset> assets;
}

/// The user cancelled an update download.
class UpdateCancelled implements Exception {
  const UpdateCancelled();
}

/// A download that isn't the file GitHub listed (wrong size or SHA-256).
class UpdateVerifyException implements Exception {
  const UpdateVerifyException(this.message);
  final String message;

  @override
  String toString() => 'UpdateVerifyException: $message';
}

/// What starting the downloaded installer did.
enum UpdateLaunch {
  /// The installer runs and replaces IRNet's files: IRNet has to quit
  /// (Windows).
  quit,

  /// The installer (or the disk image) is open in front of the user.
  opened,

  /// No app opened it; its folder is shown instead.
  shown,

  /// Android: the user first has to allow IRNet to install apps.
  needsPermission,
}

/// What "Install update" is doing.
enum UpdateStage { idle, downloading, installing, done, failed }

class UpdateInstallState {
  const UpdateInstallState(this.stage, {this.received = 0, this.total = 0, this.message});

  static const idle = UpdateInstallState(UpdateStage.idle);

  final UpdateStage stage;
  final int received;

  /// 0 when the size isn't known.
  final int total;

  /// What happened, for done and failed (and a hint on idle).
  final String? message;

  /// 0..1, or null when the size isn't known.
  double? get progress => total > 0 ? (received / total).clamp(0.0, 1.0) : null;
}

/// Asks GitHub for the latest IRNet release (drafts and pre-releases are
/// never "latest") and says whether it's newer than the running version.
class UpdateChecker {
  UpdateChecker({required this.client, this.repo = defaultRepo});

  static const defaultRepo = 'javaherisaber/ir_net';
  static const releasesPage = 'https://github.com/$defaultRepo/releases';

  final http.Client client;
  final String repo;

  /// The latest release when it's newer than [current], else null. Throws
  /// when GitHub can't be reached or answers oddly.
  Future<UpdateInfo?> newerThan(String current) async {
    final response = await client.get(
      Uri.parse('https://api.github.com/repos/$repo/releases/latest'),
      headers: const {'Accept': 'application/vnd.github+json', 'User-Agent': 'IRNet'},
    ).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) throw http.ClientException('GitHub answered ${response.statusCode}');
    final json = jsonDecode(response.body);
    if (json is! Map) throw const FormatException('Unexpected release data');
    final tag = '${json['tag_name'] ?? ''}'.trim();
    if (tag.isEmpty || json['draft'] == true || json['prerelease'] == true) return null;
    if (!isNewer(tag, current)) return null;
    final url = '${json['html_url'] ?? ''}';
    return UpdateInfo(
      version: _clean(tag),
      url: url.startsWith('https://github.com/') ? url : releasesPage,
      name: json['name'] is String ? json['name'] as String : null,
      assets: [
        if (json['assets'] is List)
          for (final a in json['assets'] as List)
            if (UpdateAsset.fromJson(a) case final asset?) asset,
      ],
    );
  }

  /// The installer for [os] ("windows", "macos", "linux" or "android") on
  /// [arch] ("x64", "arm64", …), or null when the release has none (e.g.
  /// 2.4.0 shipped no .deb), so the banner falls back to the release page.
  ///
  /// Names have changed over the years (IRNet_windows_setup.exe,
  /// IRNet_windows_1.5.0.exe, IRNet_windows_setup_2.4.0.exe), so this
  /// matches the platform word and the file type, not an exact name. A
  /// name that names a CPU must name this one (or x64 on Windows on Arm,
  /// which runs x64 installers); one that names none is taken to be x64
  /// for Windows and Linux and to be universal for macOS and Android. A
  /// file built for exactly this CPU wins over one that isn't.
  static UpdateAsset? assetFor(List<UpdateAsset> assets, {required String os, required String arch}) {
    final types = switch (os) {
      // Only the Inno setup: launchUpdate runs it with Inno's switches.
      'windows' => ['.exe'],
      'macos' => ['.dmg', '.zip'],
      'linux' => ['.deb'],
      'android' => ['.apk'],
      _ => const <String>[],
    };
    final cpu = _cpu(arch);
    UpdateAsset? best;
    var bestRank = 1 << 30;
    for (final asset in assets) {
      final name = asset.name.toLowerCase();
      final words = _words(name);
      if (!words.contains(os) && !(os == 'macos' && words.contains('mac'))) continue;
      final type = types.indexWhere(name.endsWith);
      if (type < 0) continue;
      final named = {for (final w in words) if (_cpuWords[w] case final c?) c};
      if (named.length > 1) continue;
      if (named.isNotEmpty) {
        // Windows on Arm runs the x64 installer (the setup allows x64compatible).
        if (named.single != cpu && !(os == 'windows' && cpu == 'arm64' && named.single == 'x64')) continue;
      } else if ((os == 'windows' || os == 'linux') && cpu != 'x64' && !(os == 'windows' && cpu == 'arm64')) {
        continue;
      }
      // The preferred file type first, then one built for exactly this CPU.
      final rank = type * 2 + (named.contains(cpu) ? 0 : 1);
      if (rank < bestRank) {
        best = asset;
        bestRank = rank;
      }
    }
    return best;
  }

  /// "irnet_linux_x86_64_1.0.deb" → {irnet, linux, x64, 1, 0, deb}.
  static Set<String> _words(String name) => name
      .replaceAll('x86_64', 'x64')
      .replaceAll('arm64-v8a', 'arm64')
      .replaceAll('armeabi-v7a', 'armv7')
      .split(RegExp(r'[^a-z0-9]+'))
      .where((w) => w.isNotEmpty)
      .toSet();

  static const _cpuWords = {
    'x64': 'x64',
    'amd64': 'x64',
    'arm64': 'arm64',
    'aarch64': 'arm64',
    'armv7': 'arm',
    'armhf': 'arm',
    'x86': 'x86',
    'i386': 'x86',
    'ia32': 'x86',
  };

  static String _cpu(String arch) => _cpuWords[arch.toLowerCase()] ?? arch.toLowerCase();

  /// Whether [candidate] ("v1.10.0") is a later version than [current]
  /// ("1.9.2+13"): numeric parts compared in order; a release beats a
  /// pre-release of the same numbers ("1.7.0" > "1.7.0-beta").
  static bool isNewer(String candidate, String current) => compare(candidate, current) > 0;

  static int compare(String a, String b) {
    final (na, pa) = _parse(a);
    final (nb, pb) = _parse(b);
    for (var i = 0; i < 4; i++) {
      final x = i < na.length ? na[i] : 0;
      final y = i < nb.length ? nb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    if (pa == pb) return 0;
    if (pa == null) return 1;
    if (pb == null) return -1;
    return pa.compareTo(pb);
  }

  static String _clean(String v) {
    var s = v.trim();
    if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
    return s.split('+').first;
  }

  static (List<int>, String?) _parse(String v) {
    final s = _clean(v);
    final dash = s.indexOf('-');
    final core = dash < 0 ? s : s.substring(0, dash);
    final pre = dash < 0 ? null : s.substring(dash + 1);
    final numbers = [for (final part in core.split('.')) int.tryParse(part.trim()) ?? 0];
    return (numbers, pre);
  }
}
