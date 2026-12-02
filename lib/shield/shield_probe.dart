import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../utils/ip_tools.dart';
import '../v2ray/models.dart';
import '../utils/quality_probes.dart';
import '../utils/socks_udp.dart';
import 'browser_stun_stub.dart' if (dart.library.js_interop) 'browser_stun.dart';
import 'shield_report.dart';

/// One bounded round. Closing it also aborts outstanding HTTP and UDP I/O.
class ShieldProbe {
  ShieldProbe({this.clientFactory, this.udpProbe});
  final http.Client Function(String? proxy)? clientFactory;
  final Future<String?> Function(String? proxy)? udpProbe;
  static const timeout = Duration(seconds: 6);
  final _random = Random.secure();
  final _clients = <http.Client>[];
  RawDatagramSocket? _socket;
  SocksUdpAssociation? _relay;
  BrowserStun? _browserStun;
  bool _closed = false;

  http.Client _client(String? proxy) {
    final client = clientFactory?.call(proxy) ??
        (kIsWeb
            ? http.Client()
            : IOClient(HttpClient()
              ..connectionTimeout = timeout
              ..findProxy = (_) => proxy == null ? 'DIRECT' : 'PROXY $proxy'));
    _clients.add(client);
    return client;
  }

  Future<Map?> _json(http.Client client, Uri uri) async {
    try {
      final response = await client.send(http.Request('GET', uri)..followRedirects = false);
      if (response.statusCode != 200) return null;
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (data.length + chunk.length > 16384) return null;
        data.add(chunk);
      }
      final json = jsonDecode(utf8.decode(data.takeBytes()));
      return json is Map ? json : null;
    } catch (_) {
      return null;
    }
  }

  Future<ExitInfo?> _exit(http.Client client, int family) async {
    final json = await _json(client, Uri.https('ipv$family.ipleak.net', '/json/'))
        .timeout(timeout, onTimeout: () => null);
    return parseExit(json, family);
  }

  static ExitInfo? parseExit(Map? json, int family) {
    final ip = json?['ip'];
    if (ip is! String || ip.contains(':') != (family == 6)) return null;
    // dart:io address parsing is unavailable in the browser.
    if (!kIsWeb && classifyIp(ip) != IpKind.public) return null;
    if (kIsWeb && !_validAddress(ip)) return null;
    final country = json?['country_code'];
    final zone = json?['time_zone'];
    double? number(String key, double min, double max) {
      final value = json?[key];
      return value is num && value >= min && value <= max ? value.toDouble() : null;
    }

    return (
      ip: kIsWeb ? ip : InternetAddress(ip).address,
      country: country is String && CountryHistory.validCountry(country) ? country : null,
      zone: zone is String && zone.isNotEmpty ? zone : null,
      lat: number('latitude', -90, 90),
      lon: number('longitude', -180, 180),
      radiusKm: number('accuracy_radius', 0, 20000)
    );
  }

  static bool _validAddress(String ip) {
    try {
      if (ip.contains(':')) {
        Uri.parseIPv6Address(ip);
      } else {
        Uri.parseIPv4Address(ip);
      }
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<Set<String>> _dns(http.Client client) async {
    final id = List.generate(40, (_) => _random.nextInt(16).toRadixString(16)).join();
    final json = await _json(client, Uri.https('$id-1.ipleak.net', '/dnsdetection/'))
        .timeout(timeout, onTimeout: () => null);
    final ips = json?['ip'];
    if (ips is! Map) return {};
    return {
      for (final ip in ips.keys.whereType<String>())
        if (kIsWeb ? _validAddress(ip) : classifyIp(ip) == IpKind.public)
          kIsWeb ? ip : InternetAddress(ip).address
    };
  }

  Future<ShieldSample> measure(ShieldRoute route) async {
    final control = _client(route.proxy);
    final compare = route.proxy != null;
    var devicePath = !route.android;
    if (compare && route.android && route.mode == VpnMode.tunnel) {
      // Android normally excludes IRNet. Some tunnel configurations include
      // the app. Only sample its default sockets if Android reports a VPN.
      try {
        devicePath = await const MethodChannel('ir_net/system_events')
                .invokeMethod<bool>('appUsesVpn')
                .timeout(const Duration(seconds: 1)) ==
            true;
      } catch (_) {
        devicePath = false;
      }
    }
    if (_closed) return const ShieldSample();
    final system = compare && devicePath && !kIsWeb ? _client(null) : null;
    try {
      final (v4, v6, system4, system6, dns, exitDns, udp) = await (
        _exit(control, 4),
        _exit(control, 6),
        system == null ? Future<ExitInfo?>.value() : _exit(system, 4),
        system == null ? Future<ExitInfo?>.value() : _exit(system, 6),
        system == null ? Future.value(<String>{}) : _dns(system),
        compare || route.mode == null && route.proxy == null ? _dns(control) : Future.value(<String>{}),
        route.mode != null && !devicePath && route.udpProxy == null
            ? Future<String?>.value()
            : _udpAddress(devicePath ? null : route.udpProxy),
      ).wait;
      return ShieldSample(
          ipv4: v4,
          ipv6: v6,
          system4: system4?.ip,
          system6: system6?.ip,
          systemPath: system != null,
          systemDns: dns,
          exitDns: exitDns,
          udp: udp);
    } finally {
      close();
    }
  }

  Future<String?> _udpAddress(String? proxy) async {
    try {
      if (kIsWeb) {
        _browserStun = BrowserStun();
        return await _browserStun!.measure().timeout(timeout);
      }
      return await (udpProbe ?? _stun)(proxy).timeout(timeout);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _stun(String? proxy) async {
    final target = defaultStunTargets.first;
    final id = Uint8List.fromList(List.generate(12, (_) => _random.nextInt(256)));
    final request = buildStunBindingRequest(id);
    try {
      if (proxy != null) {
        final relay = await SocksUdpAssociation.open(proxy, timeout: timeout);
        if (_closed) {
          relay.close();
          return null;
        }
        _relay = relay;
        final response = relay.datagrams.map((d) => stunMappedAddress(d, id)).where((a) => a != null).first;
        relay.send(request, target.host, target.port);
        return await response.timeout(timeout);
      }
      final addresses =
          await InternetAddress.lookup(target.host, type: InternetAddressType.IPv4).timeout(timeout);
      if (addresses.isEmpty || _closed) return null;
      final server = addresses.first;
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      if (_closed) {
        socket.close();
        return null;
      }
      _socket = socket;
      socket.writeEventsEnabled = false;
      final response = socket
          .where((e) => e == RawSocketEvent.read)
          .map((_) {
            final d = socket.receive();
            return d == null || d.address != server || d.port != target.port
                ? null
                : stunMappedAddress(d.data, id);
          })
          .where((a) => a != null)
          .first;
      socket.send(request, server, target.port);
      return await response.timeout(timeout);
    } catch (_) {
      return null;
    }
  }

  void close() {
    _closed = true;
    _browserStun?.close();
    for (final client in _clients) {
      client.close();
    }
    _clients.clear();
    _socket?.close();
    _relay?.close();
  }
}

/// IPv4 MAPPED-ADDRESS and XOR-MAPPED-ADDRESS in a STUN Binding success.
/// Only accept an answer for this particular request.
String? stunMappedAddress(Uint8List data, Uint8List id) {
  final tx = stunResponseTransactionId(data);
  if (tx == null || !listEquals(tx, id)) return null;
  final view = ByteData.sublistView(data);
  if (view.getUint16(0) != 0x0101) return null;
  final end = 20 + view.getUint16(2);
  for (int i = 20; i + 4 <= end;) {
    final type = view.getUint16(i);
    final size = view.getUint16(i + 2);
    final start = i + 4;
    if (start + size > end) return null;
    if ((type == 1 || type == 0x20) && size == 8 && data[start + 1] == 1) {
      final ip = List.generate(4, (n) => data[start + 4 + n] ^ (type == 0x20 ? data[4 + n] : 0)).join('.');
      if (classifyIp(ip) == IpKind.public) return ip;
    }
    i = start + ((size + 3) & ~3);
  }
  return null;
}
