import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'physical_link.dart';
import 'quality_probes.dart';

// ───────────────────────────── tying sockets to the link ─────────────────────────────

/// macOS `IP_BOUND_IF` (netinet/in.h).
const _ipBoundIf = 25;

/// Linux / Android `SO_BINDTODEVICE` (asm-generic/socket.h).
const _soBindToDevice = 25;

/// Windows `IP_UNICAST_IF` (ws2ipdef.h).
const _ipUnicastIf = 31;

/// The socket option that ties a socket to [link]'s interface on [os]
/// (`Platform.operatingSystem`), so it leaves by Wi-Fi / Ethernet even while
/// a VPN holds the default route; null where binding the address is enough.
@visibleForTesting
RawSocketOption? interfaceOption(PhysicalLink link, String os) {
  switch (os) {
    case 'macos' || 'ios':
      final index = link.index;
      if (index == null) return null;
      return RawSocketOption(
          RawSocketOption.levelIPv4, _ipBoundIf, Uint8List(4)..buffer.asByteData().setInt32(0, index, Endian.host));
    case 'linux' || 'android':
      return RawSocketOption(RawSocketOption.levelSocket, _soBindToDevice,
          Uint8List.fromList([...utf8.encode(link.interface), 0]));
    case 'windows':
      final index = link.index;
      if (index == null) return null;
      // An IPv4 interface index goes in network byte order.
      return RawSocketOption(
          RawSocketOption.levelIPv4, _ipUnicastIf, Uint8List(4)..buffer.asByteData().setInt32(0, index, Endian.big));
  }
  return null;
}

/// Opens sockets that leave through [link] rather than through any VPN:
/// bound to its address (enough on macOS and Windows, whose routing follows
/// the source address) and tied to its interface by a socket option
/// (needed on Linux and Android, where per-app VPN routing ignores it).
class LinkBinding {
  LinkBinding(this.link, {String? os}) : _os = os ?? Platform.operatingSystem;

  final PhysicalLink link;
  final String _os;

  /// Whether Dart's TCP sockets can be tied to the link: only by their source
  /// address, which per-app VPN routing (Linux, Android) ignores.
  bool get tcpBypassesVpn => !link.tunnelInPath || _os == 'macos' || _os == 'windows';

  Future<RawDatagramSocket> udp() async {
    final RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(link.address, 0);
    } on SocketException catch (e) {
      throw ProbeUnavailable('Can\'t use ${link.displayName}: ${e.osError?.message ?? e.message}');
    }
    final option = interfaceOption(link, _os);
    if (option != null) {
      try {
        socket.setRawOption(option);
      } catch (e) {
        // Older Linux kernels only let root tie a socket to an interface.
        // Without a VPN in the way, the address alone picks the link.
        if (!link.tunnelInPath) return socket;
        socket.close();
        throw ProbeUnavailable('Can\'t tie checks to ${link.displayName} around the VPN here '
            '(${e is SocketException ? e.osError?.message ?? e.message : e})');
      }
    }
    return socket;
  }

  /// Time to complete a TCP handshake with [address]:[port] from the link's
  /// address, or null when it didn't complete in time.
  Future<double?> tcpConnect(InternetAddress address, int port, Duration timeout) async {
    final watch = Stopwatch()..start();
    try {
      final socket = await Socket.connect(address, port, sourceAddress: link.address, timeout: timeout);
      final ms = watch.elapsedMicroseconds / 1000;
      socket.destroy();
      return ms;
    } on SocketException {
      return null;
    }
  }
}

// ───────────────────────────── DNS ─────────────────────────────

/// A DNS query (RFC 1035) for [name]: one question, recursion desired.
Uint8List buildDnsQuery(int id, String name, {int type = 1}) {
  final b = BytesBuilder()..add([id >> 8 & 0xff, id & 0xff, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
  for (final label in name.split('.')) {
    if (label.isEmpty) continue;
    final bytes = utf8.encode(label);
    b
      ..addByte(bytes.length)
      ..add(bytes);
  }
  b.add([0, type >> 8 & 0xff, type & 0xff, 0, 1]);
  return b.toBytes();
}

class DnsReply {
  const DnsReply(this.id, this.rcode, this.addresses, this.ttl);

  final int id;

  /// 0 = no error, 3 = no such name…
  final int rcode;

  /// IPv4 addresses among the answers.
  final List<InternetAddress> addresses;

  /// The shortest TTL of those answers, seconds.
  final int? ttl;
}

/// Reads a DNS response; null when [data] isn't one.
DnsReply? parseDnsReply(Uint8List data) {
  if (data.length < 12) return null;
  final view = ByteData.sublistView(data);
  final flags = view.getUint16(2);
  if (flags & 0x8000 == 0) return null; // a query, not a response
  final questions = view.getUint16(4);
  final answers = view.getUint16(6);
  var i = 12;
  int skipName(int at) {
    while (at < data.length) {
      final len = data[at];
      if (len == 0) return at + 1;
      if (len & 0xc0 == 0xc0) return at + 2;
      at += len + 1;
    }
    return data.length + 1;
  }

  for (var q = 0; q < questions; q++) {
    i = skipName(i) + 4;
  }
  final addresses = <InternetAddress>[];
  int? ttl;
  for (var a = 0; a < answers && i < data.length; a++) {
    i = skipName(i);
    if (i + 10 > data.length) break;
    final type = view.getUint16(i);
    final recordTtl = view.getUint32(i + 4);
    final length = view.getUint16(i + 8);
    i += 10;
    if (i + length > data.length) break;
    if (type == 1 && length == 4) {
      addresses.add(InternetAddress.fromRawAddress(Uint8List.sublistView(data, i, i + 4)));
      ttl = ttl == null ? recordTtl : min(ttl, recordTtl);
    }
    i += length;
  }
  return DnsReply(view.getUint16(0), flags & 0x0f, addresses, ttl);
}

/// Public resolvers abroad, asked directly: a VPN's own DNS often answers
/// with fake addresses (198.18.x.x) that only mean something inside it.
final defaultDirectResolvers = [
  InternetAddress('8.8.8.8'),
  InternetAddress('1.1.1.1'),
  InternetAddress('9.9.9.9'),
];

/// Resolvers inside Iran (Electro, TCI, Shecan): they answer while
/// international access is cut.
final iranianResolvers = [
  InternetAddress('78.157.42.100'),
  InternetAddress('217.218.155.155'),
  InternetAddress('178.22.122.100'),
];

/// Resolves names with its own queries over sockets from [socket] (tied to
/// the physical link), so neither the system's resolver nor a VPN's DNS is
/// involved. Answers are cached for their TTL (1–10 minutes) and an old one
/// is reused while no resolver answers.
class DirectResolver {
  DirectResolver({
    required this.socket,
    List<InternetAddress>? servers,
    this.port = 53,
    this.timeout = const Duration(seconds: 2),
    Random? random,
    DateTime Function()? clock,
  })  : servers = servers ?? defaultDirectResolvers,
        _random = random ?? Random(),
        _clock = clock ?? DateTime.now;

  final Future<RawDatagramSocket> Function() socket;
  final List<InternetAddress> servers;

  /// 53; tests use a local server's port.
  final int port;
  final Duration timeout;
  final Random _random;
  final DateTime Function() _clock;
  int _server = 0;
  final _cache = <String, ({List<InternetAddress> addresses, DateTime until})>{};

  static const _minTtl = Duration(minutes: 1);
  static const _maxTtl = Duration(minutes: 10);

  Future<List<InternetAddress>> lookup(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return [literal];
    final cached = _cache[host];
    if (cached != null && _clock().isBefore(cached.until)) return cached.addresses;
    for (var attempt = 0; attempt < servers.length; attempt++) {
      final server = servers[_server % servers.length];
      final answer = await query(server, host);
      final reply = answer?.reply;
      if (reply != null && reply.addresses.isNotEmpty) {
        var ttl = Duration(seconds: reply.ttl ?? 300);
        if (ttl < _minTtl) ttl = _minTtl;
        if (ttl > _maxTtl) ttl = _maxTtl;
        _cache[host] = (addresses: reply.addresses, until: _clock().add(ttl));
        return reply.addresses;
      }
      _server++;
    }
    if (cached != null) return cached.addresses;
    throw SocketException('No resolver answered for $host');
  }

  /// One query for [name] to [server]: its round trip and reply, or null
  /// when nothing came back in time.
  Future<({double ms, DnsReply reply})?> query(InternetAddress server, String name) async {
    final s = await socket();
    final id = _random.nextInt(0x10000);
    // Null when the socket fails: the link's address can go away under it
    // (Windows reports "Element not found"), and an error the socket's
    // stream has no handler for would be unhandled.
    final done = Completer<DnsReply?>();
    void fail(Object _) {
      if (!done.isCompleted) done.complete(null);
    }

    s.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = s.receive()) != null) {
        if (d!.address != server || d.port != port) continue;
        final reply = parseDnsReply(d.data);
        if (reply != null && reply.id == id && !done.isCompleted) done.complete(reply);
      }
    }, onError: fail);
    final watch = Stopwatch()..start();
    try {
      if (s.send(buildDnsQuery(id, name), server, port) == 0) return null;
      final reply = await done.future.timeout(timeout);
      if (reply == null) return null;
      return (ms: watch.elapsedMicroseconds / 1000, reply: reply);
    } on TimeoutException {
      return null;
    } on SocketException {
      return null;
    } finally {
      s.close();
    }
  }
}

/// Times DNS queries to resolvers inside Iran: a reply of any kind means
/// Iranian sites are reachable from this line.
class IranProber implements RttProber {
  IranProber(this.resolver, {List<InternetAddress>? servers, this.name = 'aparat.com'})
      : servers = servers ?? iranianResolvers;

  final DirectResolver resolver;
  final List<InternetAddress> servers;
  final String name;
  int _index = 0;

  @override
  Future<double?> probe() async {
    final server = servers[_index % servers.length];
    final answer = await resolver.query(server, name);
    if (answer == null) {
      _index++; // the next one, in case this resolver is the problem
      return null;
    }
    return answer.ms;
  }

  @override
  void reset() {}

  @override
  void close() {}
}

// ───────────────────────────── TCP ─────────────────────────────

/// HTTPS hosts abroad that answer directly from Iran (none is filtered).
const directTcpHosts = ['www.gstatic.com', 'www.google.com', 'www.cloudflare.com'];

typedef TcpConnect = Future<double?> Function(InternetAddress address, int port, Duration timeout);

/// Times TCP handshakes with HTTPS hosts abroad: one round trip end to end.
/// Tied to the physical link, so no VPN can complete the handshake itself
/// (a tunnel answers it locally in about a millisecond).
class TcpConnectProber implements RttProber {
  TcpConnectProber({
    required this.connect,
    required this.lookup,
    this.hosts = directTcpHosts,
    this.port = 443,
    this.timeout = const Duration(seconds: 3),
  });

  final TcpConnect connect;
  final HostLookup lookup;
  final List<String> hosts;
  final int port;
  final Duration timeout;

  static const rotateAfterFailures = 2;
  int _index = 0;
  int _failures = 0;

  @override
  Future<double?> probe() async {
    final host = hosts[_index % hosts.length];
    double? rtt;
    try {
      final addresses = await lookup(host);
      if (addresses.isNotEmpty) rtt = await connect(addresses.first, port, timeout);
    } on SocketException {
      rtt = null;
    }
    if (rtt == null) {
      if (++_failures % rotateAfterFailures == 0) _index++;
    } else {
      _failures = 0;
    }
    return rtt;
  }

  @override
  void reset() => _failures = 0;

  @override
  void close() {}
}

// ───────────────────────────── router ─────────────────────────────

/// One echo to [gateway] over [link]: its round trip, or null without a
/// reply. Throws [ProbeUnavailable] when it can't be sent at all.
typedef PingRouter = Future<double?> Function(PhysicalLink link, InternetAddress gateway, Duration timeout);

/// Pings the router once per probe.
class RouterPinger implements RttProber {
  RouterPinger(this.link, {PingRouter? ping, this.timeout = const Duration(seconds: 1)})
      : _ping = ping ?? pingRouter;

  final PhysicalLink link;
  final Duration timeout;
  final PingRouter _ping;

  @override
  Future<double?> probe() {
    final gateway = link.gateway;
    if (gateway == null) throw const ProbeUnavailable('No router on this connection');
    return _ping(link, gateway, timeout);
  }

  @override
  void reset() {}

  @override
  void close() {}
}

/// The system's `ping` (desktops) or Android's own echo over the link.
Future<double?> pingRouter(PhysicalLink link, InternetAddress gateway, Duration timeout) async {
  if (Platform.isAndroid) {
    try {
      final ms = await PhysicalLinkReader.pathChannel.invokeMethod<double>('ping', {
        'interface': link.interface,
        'address': gateway.address,
        'timeoutMs': timeout.inMilliseconds,
      });
      return ms;
    } on PlatformException catch (e) {
      throw ProbeUnavailable(e.message ?? 'Can\'t ping the router');
    }
  }
  final command = pingCommand(Platform.operatingSystem, link, gateway, timeout);
  if (command == null) throw const ProbeUnavailable('Can\'t ping the router here');
  final watch = Stopwatch()..start();
  final Process process;
  try {
    process = await Process.start(command.$1, command.$2, environment: const {'LC_ALL': 'C'});
  } on ProcessException catch (e) {
    throw ProbeUnavailable('Can\'t run ping: ${e.message}');
  }
  final out = process.stdout.transform(const SystemEncoding().decoder).join();
  unawaited(process.stderr.drain<void>());
  try {
    await process.exitCode.timeout(timeout + const Duration(seconds: 2));
  } on TimeoutException {
    process.kill();
    return null;
  }
  return parsePingReply(await out, elapsedMs: watch.elapsedMicroseconds / 1000);
}

/// The ping command for one echo to [gateway] out of [link] on [os].
@visibleForTesting
(String, List<String>)? pingCommand(String os, PhysicalLink link, InternetAddress gateway, Duration timeout) {
  final seconds = max(1, timeout.inSeconds);
  switch (os) {
    case 'macos':
      return ('/sbin/ping', ['-n', '-c', '1', '-t', '$seconds', '-b', link.interface, gateway.address]);
    case 'linux':
      return ('ping', ['-n', '-c', '1', '-W', '$seconds', '-I', link.interface, gateway.address]);
    case 'windows':
      return (
        'ping',
        ['-n', '1', '-w', '${timeout.inMilliseconds}', '-S', link.address.address, gateway.address]
      );
  }
  return null;
}

/// The round trip of the reply in a ping's output, or null for no reply.
/// Reply lines carry "TTL=" in every system and language; the time is read
/// where it's written in ms, else [elapsedMs] stands in.
@visibleForTesting
double? parsePingReply(String out, {double? elapsedMs}) {
  for (final line in out.split('\n')) {
    final l = line.toLowerCase();
    if (!l.contains('ttl=')) continue;
    final m = RegExp(r'[=<]\s*(\d+(?:[.,]\d+)?)\s*ms\b').firstMatch(l);
    if (m == null) return elapsedMs;
    final value = double.parse(m.group(1)!.replaceAll(',', '.'));
    // Windows writes "time<1ms".
    return l.substring(m.start, m.start + 1) == '<' ? value / 2 : value;
  }
  return null;
}

// ───────────────────────────── Android ─────────────────────────────

/// Android: a TCP handshake from a socket tied to the link's interface
/// (SO_BINDTODEVICE). Dart can only bind a TCP socket's address, which
/// Android's per-app VPN routing ignores.
TcpConnect androidTcpConnect(PhysicalLink link) => (address, port, timeout) async {
      try {
        return await PhysicalLinkReader.pathChannel.invokeMethod<double>('tcpConnect', {
          'interface': link.interface,
          'address': address.address,
          'port': port,
          'timeoutMs': timeout.inMilliseconds,
        });
      } on PlatformException catch (e) {
        throw ProbeUnavailable(e.message ?? 'Can\'t tie TCP checks to ${link.displayName}');
      }
    };
