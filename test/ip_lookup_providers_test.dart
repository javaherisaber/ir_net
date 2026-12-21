// Where the traffic comes out, from ip-api.com or, when it fails, geojs.io
// and then ipwho.is: every answer reaches the app in ip-api.com's shape.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/ui/connection_widgets.dart';
import 'package:ir_net/utils/ip_lookup.dart';

const _ip = '203.0.113.7';

final _ipApi = {
  'status': 'success',
  'country': 'Germany',
  'countryCode': 'DE',
  'regionName': 'Hesse',
  'city': 'Frankfurt am Main',
  'lat': 50.1155,
  'lon': 8.6842,
  'isp': 'Hetzner Online GmbH',
  'org': 'Hetzner',
  'as': 'AS24940 Hetzner Online GmbH',
  'query': _ip,
};

// geojs.io sends the coordinates as strings.
final _geoJs = {
  'ip': _ip,
  'country': 'Germany',
  'country_code': 'DE',
  'country_code3': 'DEU',
  'region': 'Hesse',
  'city': 'Frankfurt am Main',
  'latitude': '50.1155',
  'longitude': '8.6842',
  'organization_name': 'Hetzner Online GmbH',
  'organization': 'AS24940 Hetzner Online GmbH',
  'asn': 24940,
  'timezone': 'Europe/Berlin',
};

final _ipWhoIs = {
  'ip': _ip,
  'success': true,
  'type': 'IPv4',
  'country': 'Germany',
  'country_code': 'DE',
  'region': 'Hesse',
  'city': 'Frankfurt am Main',
  'latitude': 50.1155,
  'longitude': 8.6842,
  'connection': {'asn': 24940, 'org': 'Hetzner Online GmbH', 'isp': 'Hetzner Online GmbH', 'domain': 'hetzner.com'},
};

void main() {
  /// The hosts asked, in order.
  late List<String> asked;

  /// What each host answers; a missing host can't be reached.
  late Map<String, FutureOr<http.Response> Function(Uri)> hosts;

  setUp(() {
    asked = [];
    hosts = {
      'api.ipify.org': (_) => http.Response(_ip, 200),
      'ip-api.com': (_) => http.Response(jsonEncode(_ipApi), 200),
      'get.geojs.io': (_) => http.Response(jsonEncode(_geoJs), 200),
      'ipwho.is': (_) => http.Response(jsonEncode(_ipWhoIs), 200),
    };
  });

  http.Client client() => MockClient((request) async {
        final host = request.url.host;
        asked.add(host == 'api.ipify.org' ? host : '$host${request.url.path}');
        final answer = hosts[host];
        if (answer == null) throw SocketException('Failed host lookup: $host');
        return answer(request.url);
      });

  Future<Map<String, dynamic>> lookup({bool plainHttp = true}) =>
      lookupPublicIp(client, plainHttp: plainHttp, timeout: const Duration(milliseconds: 200));

  /// What the app reads from an answer, whichever service sent it.
  void expectFrankfurt(Map<String, dynamic> json) {
    expect(json['query'], _ip);
    expect(json['country'], 'Germany');
    expect(json['countryCode'], 'DE');
    expect(json['regionName'], 'Hesse');
    expect(json['city'], 'Frankfurt am Main');
    expect(json['isp'], 'Hetzner Online GmbH');
    expect(json['as'], 'AS24940 Hetzner Online GmbH');
    expect(json['lat'], closeTo(50.1155, 1e-6));
    expect(json['lon'], closeTo(8.6842, 1e-6));
    final info = ConnectionInfo.fromJson(json);
    expect(info.hasData, isTrue);
    expect(vpnStateOf(info), VpnState.protected);
    expect(ServerInfo.fromLookup(json)!.ip, _ip);
  }

  group('each service\'s answer', () {
    test('ip-api.com', () async {
      final json = await ipApiLookup(client, _ip, const Duration(seconds: 1));
      expectFrankfurt(json);
      expect(json['org'], 'Hetzner');
      expect(asked, ['ip-api.com/json/$_ip']);
    });

    test('geojs.io', () async {
      expectFrankfurt(await geoJsLookup(client, _ip, const Duration(seconds: 1)));
      expect(asked, ['get.geojs.io/v1/ip/geo/$_ip.json']);
      await geoJsLookup(client, null, const Duration(seconds: 1));
      expect(asked.last, 'get.geojs.io/v1/ip/geo.json', reason: 'without the address, the one it sees');
    });

    test('ipwho.is', () async {
      final json = await ipWhoIsLookup(client, _ip, const Duration(seconds: 1));
      expectFrankfurt(json);
      expect(json['org'], 'Hetzner Online GmbH');
      expect(asked, ['ipwho.is/$_ip']);
    });

    test('an answer without a place is no answer', () async {
      hosts['ip-api.com'] = (_) => http.Response('{"status":"fail","message":"private range","query":"$_ip"}', 200);
      hosts['ipwho.is'] = (_) => http.Response('{"success":false,"message":"Invalid IP address"}', 200);
      hosts['get.geojs.io'] = (_) => http.Response('{"ip":"$_ip","country_code":"nil"}', 200);
      await expectLater(ipApiLookup(client, _ip, const Duration(seconds: 1)), throwsFormatException);
      await expectLater(ipWhoIsLookup(client, _ip, const Duration(seconds: 1)), throwsFormatException);
      await expectLater(geoJsLookup(client, _ip, const Duration(seconds: 1)), throwsFormatException);
      hosts['get.geojs.io'] = (_) => http.Response('<html>blocked</html>', 200);
      await expectLater(geoJsLookup(client, _ip, const Duration(seconds: 1)), throwsFormatException);
    });

    test('geojs.io\'s "nil" and "Unknown" are left out, not shown', () async {
      hosts['get.geojs.io'] = (_) => http.Response(
          jsonEncode({..._geoJs, 'city': 'nil', 'region': 'Unknown', 'latitude': 'nil', 'organization_name': 'nil'}),
          200);
      final json = await geoJsLookup(client, _ip, const Duration(seconds: 1));
      expect(json['countryCode'], 'DE');
      expect(json.keys, isNot(contains('city')));
      expect(json.keys, isNot(contains('regionName')));
      expect(json.keys, isNot(contains('lat')));
      expect(json.keys, isNot(contains('isp')));
      expect(ConnectionInfo.fromJson(json).place, isEmpty);
    });

    test('Iran is told by its code, however the name is spelled', () {
      final json = normalizedPlace(ip: '5.160.1.1', country: 'Iran, Islamic Republic of', countryCode: 'ir');
      expect(json['countryCode'], 'IR');
      expect(vpnStateOf(ConnectionInfo.fromJson(json)), VpnState.exposed);
      expect(ServerInfo.fromLookup(json)!.isIran, isTrue);
      expect(normalizedPlace(ip: _ip, country: null, countryCode: 'DE')['country'], 'DE');
    });
  });

  group('the order they are asked in', () {
    test('ip-api.com answers first', () async {
      final json = await lookup();
      expectFrankfurt(json);
      expect(json['source'], 'ip-api.com');
      expect(asked, ['api.ipify.org', 'ip-api.com/json/$_ip']);
    });

    test('ip-api.com rate-limited: geojs.io', () async {
      hosts['ip-api.com'] = (_) => http.Response('', 429);
      final json = await lookup();
      expectFrankfurt(json);
      expect(json['source'], 'geojs.io');
      expect(asked, ['api.ipify.org', 'ip-api.com/json/$_ip', 'get.geojs.io/v1/ip/geo/$_ip.json']);
    });

    test('ip-api.com and geojs.io down: ipwho.is', () async {
      hosts.remove('ip-api.com');
      hosts['get.geojs.io'] = (_) => http.Response('Bad gateway', 502);
      final json = await lookup();
      expectFrankfurt(json);
      expect(json['source'], 'ipwho.is');
      expect(asked.last, 'ipwho.is/$_ip');
    });

    test('a service that doesn\'t answer in time is skipped', () async {
      hosts['ip-api.com'] = (_) => Completer<http.Response>().future;
      final json = await lookup();
      expect(json['source'], 'geojs.io');
    });

    test('without ipify, each reports the address it sees', () async {
      hosts.remove('api.ipify.org');
      expect((await lookup())['source'], 'ip-api.com');
      expect(asked.last, 'ip-api.com/json/');

      hosts['api.ipify.org'] = (_) => http.Response('<html>filtered</html>', 200);
      hosts.remove('ip-api.com');
      expect((await lookup())['query'], _ip);
      expect(asked.last, 'get.geojs.io/v1/ip/geo.json');
    });

    test('a page served over HTTPS skips ip-api.com, which is plain HTTP', () async {
      final json = await lookup(plainHttp: false);
      expect(json['source'], 'geojs.io');
      expect(asked.where((h) => h.startsWith('ip-api.com')), isEmpty);
    });

    test('all down: the last error comes out', () async {
      hosts.clear();
      await expectLater(lookup(), throwsA(isA<SocketException>()));
      expect(asked, [
        'api.ipify.org',
        'ip-api.com/json/',
        'get.geojs.io/v1/ip/geo.json',
        'ipwho.is/',
      ]);
    });
  });
}
