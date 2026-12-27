import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The "Iranian extra rules": Iranian IP ranges and domains from a home
/// router's lists, bundled so that they need no download. [buildExtraFiles]
/// turns them into the .dat files Xray reads.
///
/// To update them, copy the router's /etc/pbr/iran_ips.txt and
/// /etc/pbr/iran_domains.txt over the two files in assets/iran_extra/.
class IranExtraRules {
  IranExtraRules._();

  static const ipsAsset = 'assets/iran_extra/iran_ips.txt';
  static const domainsAsset = 'assets/iran_extra/iran_domains.txt';

  /// Names of their own, so they never replace the user's files or the
  /// downloaded Iran lists.
  static const ipFile = 'iran-extra-geoip.dat';
  static const siteFile = 'iran-extra-geosite.dat';
  static const files = [ipFile, siteFile];

  static const tag = 'ir';
  static const ruleLines = ['ext:$siteFile:$tag', 'ext:$ipFile:$tag'];

  /// The router has every .ir name in a rule of its own, and so none of them
  /// in the domain list.
  static const extraDomains = ['ir'];
}

/// The text lists, as the assets hold them.
typedef ExtraLists = ({Uint8List ips, Uint8List domains});

/// The .dat files by name. Throws a [FormatException] naming the first line
/// that isn't an IP range or a domain: a typo must not drop a rule silently.
Map<String, Uint8List> buildExtraFiles(ExtraLists lists) => {
      IranExtraRules.ipFile: encodeGeoIp(IranExtraRules.tag, _lines(lists.ips)),
      IranExtraRules.siteFile:
          encodeGeoSite(IranExtraRules.tag, [...IranExtraRules.extraDomains, ..._lines(lists.domains)]),
    };

/// Blank lines and # comments left out; a checkout on Windows may have CRLF.
List<String> _lines(Uint8List text) => [
      for (final line in const LineSplitter().convert(utf8.decode(text)))
        if (line.trim() case final l when l.isNotEmpty && !l.startsWith('#')) l,
    ];

// Both formats are `repeated Entry entry = 1`, an entry being `string code = 1`
// and repeated messages in field 2 (see inspectGeoFile). Xray looks the code
// up in upper case.

/// A geoip .dat file with [cidrs] (or plain IPs) under one [tag]:
/// `CIDR { bytes ip = 1; uint32 prefix = 2; }`.
Uint8List encodeGeoIp(String tag, Iterable<String> cidrs) {
  final entry = BytesBuilder(copy: false);
  _bytesField(entry, 1, ascii.encode(tag.toUpperCase()));
  for (final cidr in cidrs) {
    final slash = cidr.indexOf('/');
    final ip = InternetAddress.tryParse(slash < 0 ? cidr : cidr.substring(0, slash))?.rawAddress;
    final bits = ip == null ? null : (slash < 0 ? ip.length * 8 : int.tryParse(cidr.substring(slash + 1)));
    if (ip == null || bits == null || bits < 0 || bits > ip.length * 8) {
      throw FormatException('Not an IP range: $cidr');
    }
    final message = BytesBuilder(copy: false);
    _bytesField(message, 1, ip);
    message.addByte(2 << 3);
    _varint(message, bits);
    _bytesField(entry, 2, message.takeBytes());
  }
  return _file(entry);
}

final _domain = RegExp(r'^[a-z0-9_-]{1,63}(\.[a-z0-9_-]{1,63})*$');

/// A geosite .dat file with [domains], subdomains included, under one [tag]:
/// `Domain { Type type = 1; string value = 2; }`.
Uint8List encodeGeoSite(String tag, Iterable<String> domains) {
  const domainAndSubdomains = 2;
  final entry = BytesBuilder(copy: false);
  _bytesField(entry, 1, ascii.encode(tag.toUpperCase()));
  for (final domain in domains) {
    final name = domain.toLowerCase();
    if (!_domain.hasMatch(name)) throw FormatException('Not a domain: $domain');
    final message = BytesBuilder(copy: false)
      ..addByte(1 << 3)
      ..addByte(domainAndSubdomains);
    _bytesField(message, 2, ascii.encode(name));
    _bytesField(entry, 2, message.takeBytes());
  }
  return _file(entry);
}

Uint8List _file(BytesBuilder entry) {
  final out = BytesBuilder(copy: false);
  _bytesField(out, 1, entry.takeBytes());
  return out.takeBytes();
}

void _bytesField(BytesBuilder out, int number, List<int> payload) {
  out.addByte(number << 3 | 2);
  _varint(out, payload.length);
  out.add(payload);
}

void _varint(BytesBuilder out, int value) {
  while (value >= 0x80) {
    out.addByte(value & 0x7f | 0x80);
    value >>= 7;
  }
  out.addByte(value);
}
