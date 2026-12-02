/// Speed test servers: speedtest.net's (Ookla) and Cloudflare's.
library;

enum SpeedServerKind { ookla, cloudflare }

/// A server the speed test can run against.
///
/// Ookla servers come from speedtest.net's server list, which is ordered by
/// distance from the IP that asks, so it follows the VPN's exit when the list
/// is fetched through IRNet's proxy. They are reached over HTTPS on
/// [host] (an Ookla `*.prod.hosts.ooklaserver.net` alias with a valid
/// certificate): plain HTTP only gets a redirect from current servers.
class SpeedServer {
  const SpeedServer({
    required this.kind,
    required this.id,
    required this.sponsor,
    required this.city,
    required this.country,
    required this.host,
    this.countryCode,
    this.lat,
    this.lon,
    this.distanceKm,
    this.secure = true,
    this.label,
  });

  final SpeedServerKind kind;
  final String id;

  /// Who runs it ("Irancell", "Hetzner").
  final String sponsor;
  final String city;
  final String country;
  final String? countryCode;

  /// "host:port" the requests go to.
  final String host;
  final double? lat;
  final double? lon;

  /// From the IP that fetched the list, as speedtest.net reports it.
  final int? distanceKm;

  /// HTTPS (every real server); tests use plain HTTP.
  final bool secure;

  /// Host name shown to the user, when it differs from [host].
  final String? label;

  static const _ooklaAlias = '.prod.hosts.ooklaserver.net';

  /// Cloudflare's speed test, served from its nearest edge. Always offered:
  /// it answers both from Iran and through the VPN, so it stands in when
  /// speedtest.net's list can't be loaded.
  static const cloudflare = SpeedServer(
    kind: SpeedServerKind.cloudflare,
    id: 'cloudflare',
    sponsor: 'Cloudflare',
    city: 'Nearest edge',
    country: '',
    host: 'speed.cloudflare.com',
  );

  Uri get base => Uri.parse('${secure ? 'https' : 'http'}://$host');

  /// "speedtest1.irancell.ir:8080" rather than its long Ookla alias.
  String get displayHost => label ?? host.replaceFirst(_ooklaAlias, '');

  /// "Tehran, Iran" / "Frankfurt (FRA)".
  String get place {
    if (country.isEmpty || city.toLowerCase() == country.toLowerCase()) return city;
    if (city.isEmpty) return country;
    return '$city, $country';
  }

  bool get isCloudflare => kind == SpeedServerKind.cloudflare;

  /// Answers fast with a tiny body; the probe checks it's a speed server.
  Uri pingUri(String nonce) => isCloudflare
      ? base.replace(path: '/__down', queryParameters: {'bytes': '0', 'r': nonce})
      : base.replace(path: '/hello', queryParameters: {'nocache': nonce});

  Uri downloadUri(int bytes, String nonce) => isCloudflare
      ? base.replace(path: '/__down', queryParameters: {'bytes': '$bytes', 'r': nonce})
      : base.replace(path: '/download', queryParameters: {'nocache': nonce, 'size': '$bytes'});

  Uri uploadUri(String nonce) => isCloudflare
      ? base.replace(path: '/__up', queryParameters: {'r': nonce})
      : base.replace(path: '/upload', queryParameters: {'nocache': nonce});

  /// This Cloudflare server with the edge that answered ("FRA").
  SpeedServer withEdge(String colo) {
    final known = cloudflareEdges[colo.toUpperCase()];
    return SpeedServer(
      kind: kind,
      id: id,
      sponsor: sponsor,
      city: known == null ? 'Edge $colo' : '${known.$1} ($colo)',
      country: known?.$2 ?? '',
      countryCode: known?.$3,
      host: host,
      secure: secure,
      label: label,
    );
  }

  /// One entry of `https://www.speedtest.net/api/js/servers`.
  static SpeedServer? fromOokla(Map<String, dynamic> json) {
    final host = json['host'];
    if (host is! String || host.isEmpty) return null;
    final url = json['url'];
    // The list's "url" names the server's own host name; "host" may be the
    // Ookla alias that carries the TLS certificate.
    String? label;
    if (url is String) {
      final u = Uri.tryParse(url);
      if (u != null && u.host.isNotEmpty) label = u.hasPort ? '${u.host}:${u.port}' : u.host;
    }
    return SpeedServer(
      kind: SpeedServerKind.ookla,
      id: '${json['id'] ?? host}',
      sponsor: _text(json['sponsor']) ?? host,
      city: _text(json['name']) ?? '',
      country: _text(json['country']) ?? '',
      countryCode: _text(json['cc'])?.toUpperCase(),
      host: host,
      lat: _num(json['lat']),
      lon: _num(json['lon']),
      distanceKm: _num(json['distance'])?.round(),
      label: label,
    );
  }

  static List<SpeedServer> listFromOokla(Object? json) {
    if (json is! List) throw const FormatException('Server list isn\'t a list');
    final servers = <SpeedServer>[];
    final seen = <String>{};
    for (final e in json) {
      if (e is! Map) continue;
      final m = Map<String, dynamic>.from(e);
      // Only servers speedtest.net found working over HTTPS.
      final https = m['https_functional'];
      if (https != null && https != 1 && https != '1' && https != true) continue;
      final s = fromOokla(m);
      if (s != null && seen.add(s.id)) servers.add(s);
    }
    return servers;
  }

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'id': id,
        'sponsor': sponsor,
        'city': city,
        'country': country,
        if (countryCode != null) 'cc': countryCode,
        'host': host,
        if (lat != null) 'lat': lat,
        if (lon != null) 'lon': lon,
        if (distanceKm != null) 'distance': distanceKm,
        if (!secure) 'secure': false,
        if (label != null) 'label': label,
      };

  static SpeedServer? fromJson(Object? json) {
    if (json is! Map) return null;
    final host = json['host'];
    if (host is! String) return null;
    final kind = SpeedServerKind.values.where((k) => k.name == json['kind']).firstOrNull;
    if (kind == null) return null;
    return SpeedServer(
      kind: kind,
      id: '${json['id'] ?? host}',
      sponsor: _text(json['sponsor']) ?? host,
      city: _text(json['city']) ?? '',
      country: _text(json['country']) ?? '',
      countryCode: _text(json['cc']),
      host: host,
      lat: _num(json['lat']),
      lon: _num(json['lon']),
      distanceKm: _num(json['distance'])?.round(),
      secure: json['secure'] != false,
      label: _text(json['label']),
    );
  }

  @override
  bool operator ==(Object other) => other is SpeedServer && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => 'SpeedServer($sponsor, $place, $host)';

  static String? _text(Object? v) {
    if (v == null) return null;
    final s = '$v'.trim();
    return s.isEmpty ? null : s;
  }

  static double? _num(Object? v) => v is num ? v.toDouble() : (v is String ? double.tryParse(v) : null);
}

/// Cloudflare edges a test from Iran or a nearby VPN exit tends to land on:
/// IATA code → (city, country, country code). Others show by their code.
const cloudflareEdges = <String, (String, String, String)>{
  'AMS': ('Amsterdam', 'Netherlands', 'NL'),
  'ARN': ('Stockholm', 'Sweden', 'SE'),
  'ATH': ('Athens', 'Greece', 'GR'),
  'BAH': ('Manama', 'Bahrain', 'BH'),
  'BEG': ('Belgrade', 'Serbia', 'RS'),
  'BUD': ('Budapest', 'Hungary', 'HU'),
  'CDG': ('Paris', 'France', 'FR'),
  'CPH': ('Copenhagen', 'Denmark', 'DK'),
  'DOH': ('Doha', 'Qatar', 'QA'),
  'DUS': ('Düsseldorf', 'Germany', 'DE'),
  'DXB': ('Dubai', 'United Arab Emirates', 'AE'),
  'EVN': ('Yerevan', 'Armenia', 'AM'),
  'FRA': ('Frankfurt', 'Germany', 'DE'),
  'GYD': ('Baku', 'Azerbaijan', 'AZ'),
  'HAM': ('Hamburg', 'Germany', 'DE'),
  'HEL': ('Helsinki', 'Finland', 'FI'),
  'IST': ('Istanbul', 'Turkey', 'TR'),
  'KBP': ('Kyiv', 'Ukraine', 'UA'),
  'KWI': ('Kuwait City', 'Kuwait', 'KW'),
  'LHR': ('London', 'United Kingdom', 'GB'),
  'MAD': ('Madrid', 'Spain', 'ES'),
  'MAN': ('Manchester', 'United Kingdom', 'GB'),
  'MCT': ('Muscat', 'Oman', 'OM'),
  'MRS': ('Marseille', 'France', 'FR'),
  'MUC': ('Munich', 'Germany', 'DE'),
  'MXP': ('Milan', 'Italy', 'IT'),
  'OSL': ('Oslo', 'Norway', 'NO'),
  'OTP': ('Bucharest', 'Romania', 'RO'),
  'PRG': ('Prague', 'Czechia', 'CZ'),
  'RUH': ('Riyadh', 'Saudi Arabia', 'SA'),
  'JED': ('Jeddah', 'Saudi Arabia', 'SA'),
  'SOF': ('Sofia', 'Bulgaria', 'BG'),
  'TBS': ('Tbilisi', 'Georgia', 'GE'),
  'VIE': ('Vienna', 'Austria', 'AT'),
  'WAW': ('Warsaw', 'Poland', 'PL'),
  'ZRH': ('Zurich', 'Switzerland', 'CH'),
  'IAD': ('Ashburn', 'United States', 'US'),
  'EWR': ('Newark', 'United States', 'US'),
  'LAX': ('Los Angeles', 'United States', 'US'),
  'SIN': ('Singapore', 'Singapore', 'SG'),
  'BOM': ('Mumbai', 'India', 'IN'),
  'KHI': ('Karachi', 'Pakistan', 'PK'),
};
