import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show chunkedCoding;

http.Client? createKerioLanClient(Uri server) {
  if (server.scheme != 'http' ||
      server.host.isEmpty ||
      server.userInfo.isNotEmpty ||
      server.path.isNotEmpty ||
      server.hasQuery ||
      server.hasFragment) {
    return null;
  }
  return _KerioLanClient(server);
}

typedef _NativeExchange = Int32 Function(
    Pointer<Uint8>, Int32, Int32, Uint64, Pointer<Uint32>, Pointer<Uint8>, Int32, Pointer<Uint8>, Int32, Int32);
typedef _Exchange = int Function(
    Pointer<Uint8>, int, int, int, Pointer<Uint32>, Pointer<Uint8>, int, Pointer<Uint8>, int, int);
typedef _Reply = ({int index, int status, Uint8List bytes});
typedef _Endpoint = ({Uint8List address, int network});

/// A session is scoped to the saved origin and the interface that accepted
/// its login. Redirects are returned to KerioUtils with the original cookies.
class _KerioLanClient extends http.BaseClient {
  _KerioLanClient(this.server);
  final Uri server;
  _Endpoint? _peer;
  int _index = 0;

  Future<List<_Endpoint>> _resolve() async {
    if (_peer != null) return [_peer!];
    final literal = InternetAddress.tryParse(server.host);
    if (Platform.isAndroid) {
      final result = await const MethodChannel('ir_net/system_events').invokeMapMethod<String, dynamic>(
          'kerioLanNetwork', {'host': server.host}).timeout(const Duration(seconds: 3));
      if (result == null) return [];
      return [
        for (final ip in result['addresses'] as List) (address: ip as Uint8List, network: result['handle'] as int)
      ];
    }
    final addresses =
        literal == null ? await InternetAddress.lookup(server.host).timeout(const Duration(seconds: 3)) : [literal];
    return [for (final ip in addresses) (address: ip.rawAddress, network: 0)];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method != 'POST' ||
        request.url.origin != server.origin ||
        !const {'/internal/dologin.php', '/lib/api/jsonrpc/'}.contains(request.url.path)) {
      throw ArgumentError('Unexpected Kerio request');
    }
    final body = await request.finalize().toBytes();
    final headers = Map<String, String>.of(request.headers)
      ..removeWhere((k, _) => const {'host', 'content-length', 'connection'}.contains(k.toLowerCase()));
    final head = StringBuffer('POST ${request.url.path} HTTP/1.0\r\n')
      ..write('Host: ${server.authority}\r\nConnection: close\r\nContent-Length: ${body.length}\r\n');
    for (final h in headers.entries) {
      if (h.value.contains(RegExp(r'[\r\n]'))) throw const FormatException('Invalid Kerio header');
      head.write('${h.key}: ${h.value}\r\n');
    }
    final wire = (BytesBuilder()
          ..add(latin1.encode('$head\r\n'))
          ..add(body))
        .takeBytes();
    try {
      final elapsed = Stopwatch()..start();
      final endpoints = await _resolve();
      final port = server.port;
      final index = _index;
      for (final peer in endpoints) {
        final remainingMs = 6000 - elapsed.elapsedMilliseconds;
        if (remainingMs <= 0) break;
        final reply = await Isolate.run(() => _exchange(peer, port, index, wire, remainingMs));
        if (reply.status == -1) continue; // No request bytes sent.
        if (reply.status < 0) break;
        _peer = peer;
        _index = reply.index;
        return decodeKerioLanResponse(reply.bytes, request);
      }
    } catch (_) {
      // Includes an unavailable OS API, denied binding, DNS failure or a
      // truncated response. Keep credentials and session headers out of logs.
    }
    throw http.ClientException('Kerio could not be reached over the local network');
  }
}

_Reply _exchange(_Endpoint peer, int port, int index, Uint8List wire, int remainingMs) {
  final lib = Platform.isAndroid
      ? DynamicLibrary.open('libkerio_lan.so')
      : Platform.isWindows
          ? DynamicLibrary.executable()
          : DynamicLibrary.process();
  final exchange = lib.lookupFunction<_NativeExchange, _Exchange>('irnet_kerio_exchange');
  const capacity = 1024 * 1024;
  return using((arena) {
    final address = arena<Uint8>(peer.address.length);
    final request = arena<Uint8>(wire.length);
    final response = arena<Uint8>(capacity);
    final chosen = arena<Uint32>()..value = index;
    address.asTypedList(peer.address.length).setAll(0, peer.address);
    request.asTypedList(wire.length).setAll(0, wire);
    final n = exchange(address, peer.address.length, port, peer.network, chosen, request, wire.length, response,
        capacity, remainingMs);
    return (index: chosen.value, status: n, bytes: n < 0 ? Uint8List(0) : Uint8List.fromList(response.asTypedList(n)));
  });
}

http.StreamedResponse decodeKerioLanResponse(Uint8List wire, http.BaseRequest request) {
  int end = -1;
  for (int i = 0; i + 3 < wire.length && i < 65536; i++) {
    if (wire[i] == 13 && wire[i + 1] == 10 && wire[i + 2] == 13 && wire[i + 3] == 10) {
      end = i;
      break;
    }
  }
  if (end < 0) throw const FormatException('Incomplete HTTP headers');
  final lines = latin1.decode(wire.sublist(0, end)).split('\r\n');
  final status = RegExp(r'^HTTP/1\.[01] (\d{3})(?: |$)').firstMatch(lines.first);
  if (status == null) throw const FormatException('Invalid HTTP response');
  final headers = <String, String>{};
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon < 1) throw const FormatException('Invalid HTTP header');
    final name = line.substring(0, colon).toLowerCase();
    final value = line.substring(colon + 1).trim();
    headers.update(name, (old) => '$old, $value', ifAbsent: () => value);
  }
  List<int> body = Uint8List.sublistView(wire, end + 4);
  if (headers['transfer-encoding']?.toLowerCase() == 'chunked') {
    body = chunkedCoding.decode(body);
  } else if (headers.containsKey('content-length') && int.parse(headers['content-length']!) != body.length) {
    throw const FormatException('Incomplete HTTP body');
  }
  return http.StreamedResponse(Stream.value(body), int.parse(status[1]!), headers: headers, request: request);
}
