// Where IRNet's traffic comes out: the public IP and where it is.
//
// ip-api.com answers first. When it can't be reached, is rate-limited or has
// no answer, geojs.io and then ipwho.is are asked instead. Whichever one
// answers, the result has ip-api.com's shape (query, country, countryCode,
// regionName, city, isp, org, as, lat, lon), which the Connection section,
// the tray, the shield and the quality history read.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// One location service: the answer for [ip] (or, when null, for the address
/// the service sees), in ip-api.com's shape. Throws when it has none.
typedef IpLocationProvider = Future<Map<String, dynamic>> Function(
    http.Client Function() client, String? ip, Duration timeout);

/// ip-api.com's fields: status, message, country, countryCode, regionName,
/// city, lat, lon, isp, org, as, query.
const ipApiFields = 61147;

/// The services in the order they are asked. ip-api.com is plain HTTP only
/// (its free tier), so a page served over HTTPS can't reach it: [plainHttp]
/// false leaves it out.
List<({String name, IpLocationProvider provider})> ipLocationProviders({bool plainHttp = true}) => [
      if (plainHttp) (name: 'ip-api.com', provider: ipApiLookup),
      (name: 'geojs.io', provider: geoJsLookup),
      (name: 'ipwho.is', provider: ipWhoIsLookup),
    ];

/// The public IPv4 from ipify, then its location from the first service in
/// [providers] that has it. Without ipify each service reports the address
/// it sees. Each request gets [timeout]. Throws the last service's error when
/// none of them answers.
Future<Map<String, dynamic>> lookupPublicIp(
  http.Client Function() client, {
  bool plainHttp = true,
  Duration timeout = const Duration(seconds: 6),
  List<({String name, IpLocationProvider provider})>? providers,
}) async {
  final ip = await _ipify(client, timeout);
  Exception? last;
  for (final p in providers ?? ipLocationProviders(plainHttp: plainHttp)) {
    try {
      return {...await p.provider(client, ip, timeout), 'source': p.name};
    } on Exception catch (e) {
      last = e;
    }
  }
  throw last ?? const FormatException('No location service to ask');
}

final _ipPattern = RegExp(r'^[0-9A-Fa-f:.]{3,45}$');

/// The public IPv4 (api.ipify.org has no IPv6), or null when ipify can't be
/// reached: the location services then report the address they see.
Future<String?> _ipify(http.Client Function() client, Duration timeout) async {
  try {
    final response = await client().get(Uri.parse('https://api.ipify.org')).timeout(timeout);
    final body = response.body.trim();
    return response.statusCode == 200 && _ipPattern.hasMatch(body) ? body : null;
  } on Exception {
    return null;
  }
}

Future<Map> _getJson(http.Client Function() client, Uri uri, Duration timeout) async {
  final response = await client().get(uri).timeout(timeout);
  if (response.statusCode != 200) throw http.ClientException('HTTP ${response.statusCode}', uri);
  final answer = jsonDecode(response.body);
  if (answer is Map) return answer;
  if (answer is List && answer.isNotEmpty && answer.first is Map) return answer.first as Map;
  throw FormatException('No location in the answer from ${uri.host}');
}

/// http://ip-api.com/json/<ip>
Future<Map<String, dynamic>> ipApiLookup(http.Client Function() client, String? ip, Duration timeout) async {
  final uri = Uri.parse('http://ip-api.com/json/${ip ?? ''}?fields=$ipApiFields');
  final a = await _getJson(client, uri, timeout);
  if (a['status'] == 'fail') throw FormatException('ip-api.com: ${a['message'] ?? 'no answer'}');
  return normalizedPlace(
    ip: a['query'],
    country: a['country'],
    countryCode: a['countryCode'],
    region: a['regionName'],
    city: a['city'],
    isp: a['isp'],
    org: a['org'],
    as: a['as'],
    lat: a['lat'],
    lon: a['lon'],
  );
}

/// https://get.geojs.io/v1/ip/geo/<ip>.json
Future<Map<String, dynamic>> geoJsLookup(http.Client Function() client, String? ip, Duration timeout) async {
  final uri = Uri.parse(ip == null ? 'https://get.geojs.io/v1/ip/geo.json' : 'https://get.geojs.io/v1/ip/geo/$ip.json');
  final a = await _getJson(client, uri, timeout);
  final owner = a['organization_name'];
  return normalizedPlace(
    ip: a['ip'],
    country: a['country'],
    countryCode: a['country_code'],
    region: a['region'],
    city: a['city'],
    isp: owner,
    org: owner,
    // "AS24940 Hetzner Online GmbH", like ip-api.com's.
    as: a['organization'] ?? (a['asn'] == null ? null : 'AS${a['asn']}'),
    lat: a['latitude'],
    lon: a['longitude'],
  );
}

/// https://ipwho.is/<ip>
Future<Map<String, dynamic>> ipWhoIsLookup(http.Client Function() client, String? ip, Duration timeout) async {
  final a = await _getJson(client, Uri.parse('https://ipwho.is/${ip ?? ''}'), timeout);
  if (a['success'] == false) throw FormatException('ipwho.is: ${a['message'] ?? 'no answer'}');
  final connection = a['connection'] is Map ? a['connection'] as Map : const {};
  final asn = connection['asn'], org = connection['org'];
  return normalizedPlace(
    ip: a['ip'],
    country: a['country'],
    countryCode: a['country_code'],
    region: a['region'],
    city: a['city'],
    isp: connection['isp'] ?? org,
    org: org,
    as: asn == null ? null : ['AS$asn', if (org is String && org.isNotEmpty) org].join(' '),
    lat: a['latitude'],
    lon: a['longitude'],
  );
}

/// An answer in ip-api.com's shape, leaving out what isn't known. Throws
/// unless it has an address and a two-letter country code: without them the
/// app can't tell where the traffic comes out.
Map<String, dynamic> normalizedPlace({
  required Object? ip,
  required Object? country,
  required Object? countryCode,
  Object? region,
  Object? city,
  Object? isp,
  Object? org,
  Object? as,
  Object? lat,
  Object? lon,
}) {
  // geojs.io writes "nil" or "Unknown" for what it doesn't know.
  String? s(Object? v) {
    final t = v is String ? v.trim() : (v is num ? '$v' : null);
    return t == null || t.isEmpty || t == 'nil' || t == 'Unknown' ? null : t;
  }

  double? n(Object? v) => v is num ? v.toDouble() : (v is String ? double.tryParse(v.trim()) : null);

  final query = s(ip), code = s(countryCode)?.toUpperCase();
  if (query == null || !_ipPattern.hasMatch(query)) throw const FormatException('No address in the answer');
  if (code == null || !RegExp(r'^[A-Z]{2}$').hasMatch(code)) throw const FormatException('No country in the answer');
  final latitude = n(lat), longitude = n(lon);
  return {
    'query': query,
    'country': s(country) ?? code,
    'countryCode': code,
    if (s(region) != null) 'regionName': s(region),
    if (s(city) != null) 'city': s(city),
    if (s(isp) != null) 'isp': s(isp),
    if (s(org) != null) 'org': s(org),
    if (s(as) != null) 'as': s(as),
    if (latitude != null && longitude != null) ...{'lat': latitude, 'lon': longitude},
  };
}
