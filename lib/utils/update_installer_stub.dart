import 'package:http/http.dart' as http;

import 'update_checker.dart';

/// No downloads or installers on the web: the banner links to the release.
String? get updateOs => null;

String get updateArch => '';

class UpdateDownload {
  UpdateDownload({required this.client, required this.asset, String? directory});

  final http.Client client;
  final UpdateAsset asset;

  Future<String> start({void Function(int received, int total)? onProgress}) =>
      Future.error(UnsupportedError('Updates are installed from the release page here'));

  bool get cancelled => false;

  void cancel() {}
}

Future<UpdateLaunch> launchUpdate(String path) =>
    Future.error(UnsupportedError('Updates are installed from the release page here'));
