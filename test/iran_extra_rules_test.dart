import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/v2ray/geo_assets.dart';
import 'package:ir_net/v2ray/iran_extra_rules.dart';
import 'package:ir_net/v2ray/kill_switch.dart';
import 'package:ir_net/v2ray_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/v2ray_fakes.dart';

Uint8List _text(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('the .dat files', () {
    test('geoip: tag, address bytes and prefix, IPv6 and plain IPs too', () {
      final bytes = encodeGeoIp('extra', ['5.112.0.0/12', '1.2.3.4', '2001:db8::/32']);
      expect(bytes, [
        0x0a, 49, // entry
        0x0a, 5, ...ascii.encode('EXTRA'),
        0x12, 8, 0x0a, 4, 5, 112, 0, 0, 0x10, 12,
        0x12, 8, 0x0a, 4, 1, 2, 3, 4, 0x10, 32,
        0x12, 20, 0x0a, 16, 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10, 32,
      ]);
      final info = inspectGeoFile(bytes)!;
      expect(info.kind, GeoKind.ip);
      expect(info.tags, ['extra']);
    });

    test('geosite: each name with its subdomains, in lower case', () {
      final bytes = encodeGeoSite('extra', ['ir', 'Snapp.Taxi']);
      expect(bytes, [
        0x0a, 31, //
        0x0a, 5, ...ascii.encode('EXTRA'),
        0x12, 6, 0x08, 2, 0x12, 2, ...ascii.encode('ir'),
        0x12, 14, 0x08, 2, 0x12, 10, ...ascii.encode('snapp.taxi'),
      ]);
      final info = inspectGeoFile(bytes)!;
      expect(info.kind, GeoKind.site);
      expect(info.tags, ['extra']);
    });

    test('a line that is neither is named, not dropped', () {
      for (final bad in ['5.112.0.0/33', '5.112.0/12', '5.112.0.0/', 'snapp.ir', '::1/129']) {
        expect(() => encodeGeoIp('t', [bad]),
            throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(bad))));
      }
      for (final bad in ['two words.com', 'https://a.com', 'a..com', '.com', 'دیجی.com']) {
        expect(() => encodeGeoSite('t', [bad]),
            throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(bad))));
      }
    });

    test('Windows line endings, blank lines and comments make no difference', () {
      final plain = buildExtraFiles((ips: _text('5.112.0.0/12\n'), domains: _text('a.com\nb.com\n')));
      final messy = buildExtraFiles(
          (ips: _text('# Irancell\r\n5.112.0.0/12\r\n\r\n'), domains: _text('a.com\r\n\r\n  b.com')));
      expect(messy, plain);
    });
  });

  test('the lists that ship are complete and valid', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    List<String> lines(String asset) =>
        File(asset).readAsLinesSync().map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final ips = lines(IranExtraRules.ipsAsset);
    final domains = lines(IranExtraRules.domainsAsset);
    // As the settings card says.
    expect(ips.length, inInclusiveRange(1650, 1750));
    expect(domains.length, inInclusiveRange(61500, 62500));
    expect(domains, containsAll(['digikala.com', 'aparat.com']));

    // Through the app's bundle: pubspec.yaml has to list them.
    Future<Uint8List> bundled(String asset) async => Uint8List.sublistView(await rootBundle.load(asset));
    final files = buildExtraFiles((
      ips: await bundled(IranExtraRules.ipsAsset),
      domains: await bundled(IranExtraRules.domainsAsset),
    ));
    expect(files.keys, IranExtraRules.files);
    for (final bytes in files.values) {
      expect(inspectGeoFile(bytes)!.tags, [IranExtraRules.tag]);
    }

    // IRNet asks these for its own address: going direct, they'd show the
    // real one while the VPN is on.
    const own = ['api.ipify.org', 'ip-api.com', 'get.geojs.io', 'ipwho.is', 'www.gstatic.com', 'cp.cloudflare.com'];
    final all = {...IranExtraRules.extraDomains, ...domains};
    for (final host in own) {
      final labels = host.split('.');
      expect([for (var i = 0; i < labels.length; i++) labels.skip(i).join('.')].where(all.contains), isEmpty,
          reason: host);
    }
  });

  group('the switch', () {
    late Directory tmp;
    late FakeEngine engine;
    late V2rayBloc bloc;
    late Map<String, String> assets;
    Object? assetError;

    V2rayBloc newBloc() => V2rayBloc(
          engine: engine,
          killSwitch: () => null as KillSwitch?,
          // The downloaded Iran lists.
          httpClient: () => MockClient((req) async => switch (req.url.pathSegments.last) {
                'geoip-lite.dat' => http.Response.bytes(encodeGeoIp('ir', ['2.176.0.0/12']), 200),
                'geosite-lite.dat' => http.Response.bytes(encodeGeoSite('ir', ['snapp.ir']), 200),
                _ => http.Response('', 404),
              }),
          loadAsset: (name) async {
            if (assetError != null) throw assetError!;
            return ByteData.sublistView(_text(assets[name]!));
          },
        );

    File file(String name) => File('${tmp.path}/$name');

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('irnet_extra');
      engine = FakeEngine(tmp);
      assets = {IranExtraRules.ipsAsset: '5.112.0.0/12\n', IranExtraRules.domainsAsset: 'digikala.com\n'};
      assetError = null;
      bloc = newBloc();
      await bloc.initialize();
      await bloc.importText('trojan://pw@t.example.com:443?security=tls#T');
    });
    tearDown(() async {
      await bloc.dispose();
      await tmp.delete(recursive: true);
    });

    test('sends the list direct, on a VPN that is on too, and stops when turned off', () async {
      await bloc.connect();
      expect(engine.connects.last.rules.isEmpty, isTrue);

      expect(await bloc.setIranExtra(true), isNull);
      expect(bloc.value.settings.iranExtra, isTrue);
      expect(engine.connects, hasLength(2), reason: 'applied once');
      final rules = engine.connects.last.rules;
      expect(rules.domains, ['ext:iran-extra-geosite.dat:ir']);
      expect(rules.ips, ['ext:iran-extra-geoip.dat:ir']);
      expect(rules.osIps, isEmpty, reason: 'thousands of routes or proxy exceptions would choke the system');
      expect(rules.osDomains, isEmpty);
      expect(file(IranExtraRules.ipFile).readAsBytesSync(), encodeGeoIp('ir', ['5.112.0.0/12']));
      expect(file(IranExtraRules.siteFile).readAsBytesSync(), encodeGeoSite('ir', ['ir', 'digikala.com']));

      expect(await bloc.setIranExtra(false), isNull);
      expect(engine.connects, hasLength(3));
      expect(engine.connects.last.rules.isEmpty, isTrue);
    });

    test('a list that can\'t be set up leaves the switch off and the VPN alone', () async {
      await bloc.connect();
      assetError = 'no such asset';
      expect(await bloc.setIranExtra(true), contains('no such asset'));
      expect(bloc.value.settings.iranExtra, isFalse);
      assetError = null;
      assets[IranExtraRules.ipsAsset] = '5.112.0.0/12\nnonsense\n';
      expect(await bloc.setIranExtra(true), 'Not an IP range: nonsense');
      expect(bloc.value.settings.iranExtra, isFalse);
      expect(engine.connects, hasLength(1));
    });

    test('an IRNet with a newer list uses it from the next connect on', () async {
      await bloc.setIranExtra(true);
      await bloc.dispose();
      assets[IranExtraRules.domainsAsset] = 'digikala.com\nsnapp.taxi\n';
      bloc = newBloc();
      await bloc.initialize();
      expect(bloc.value.settings.iranExtra, isTrue);
      await bloc.connect();
      expect(file(IranExtraRules.siteFile).readAsBytesSync(), encodeGeoSite('ir', ['ir', 'digikala.com', 'snapp.taxi']));
      expect(engine.connects.single.rules.domains, IranExtraRules.ruleLines.take(1));
    });

    test('a list that can\'t be refreshed doesn\'t keep the VPN from connecting', () async {
      await bloc.setIranExtra(true);
      await bloc.dispose();
      bloc = newBloc();
      await bloc.initialize();
      assetError = 'no such asset';
      await bloc.connect();
      expect(bloc.value.connection.isConnected, isTrue);
      expect(engine.connects.single.rules.domains, isNotEmpty, reason: 'the files from before still work');
    });

    test('a write that fails leaves the files from before whole', () async {
      await bloc.setIranExtra(true);
      final before = file(IranExtraRules.siteFile).readAsBytesSync();
      await bloc.dispose();
      assets[IranExtraRules.domainsAsset] = 'digikala.com\nsnapp.taxi\n';
      final blocker = Directory('${file(IranExtraRules.siteFile).path}.new')..createSync(); // can't be written as a file
      bloc = newBloc();
      await bloc.initialize();
      await bloc.connect();
      expect(bloc.value.connection.isConnected, isTrue);
      expect(file(IranExtraRules.siteFile).readAsBytesSync(), before);

      blocker.deleteSync();
      await bloc.connect();
      expect(file(IranExtraRules.siteFile).readAsBytesSync(), isNot(before), reason: 'tried again');
      expect(tmp.listSync().map((e) => e.path).where((f) => !f.endsWith('.dat')), isEmpty);
    });

    test('removing one of its files turns it off; turning it on brings the file back', () async {
      await bloc.setIranExtra(true);
      await bloc.removeGeoAsset(IranExtraRules.ipFile);
      expect(bloc.value.settings.iranExtra, isFalse);
      expect(bloc.compiledRules.isEmpty, isTrue);
      expect(file(IranExtraRules.ipFile).existsSync(), isFalse);
      expect(await bloc.setIranExtra(true), isNull);
      expect(file(IranExtraRules.ipFile).existsSync(), isTrue);
      expect(bloc.compiledRules.ips, hasLength(1));
    });

    test('works beside the downloaded list and the user\'s own rules', () async {
      await bloc.setRules('example.com');
      await bloc.setIranDirect(true);
      await bloc.setIranExtra(true);
      expect(bloc.compiledRules.domains,
          ['domain:example.com', 'ext:iran-geosite.dat:ir', 'ext:iran-extra-geosite.dat:ir']);
      expect(bloc.compiledRules.ips, ['ext:iran-geoip.dat:ir', 'ext:iran-extra-geoip.dat:ir']);
      expect(bloc.compiledRules.issues, isEmpty);
    });
  });
}
