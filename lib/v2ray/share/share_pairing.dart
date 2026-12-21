/// Pairing a device with a 6-digit code, and finding sharing devices on the
/// local network.
///
/// Pairing runs SRP-6a (RFC 5054 2048-bit group, SHA-256) over one TCP
/// connection to the sharing device:
///   device → sharer  {"t":"hello"}
///   sharer → device  {"t":"challenge","salt","B"}
///   device → sharer  {"t":"proof","A","M1","name","pub","mac"}
///   sharer → device  {"t":"welcome","M2","cfg","mac"} or {"t":"denied"}
/// Both sides prove they know the code without sending it, and someone who
/// records the exchange can't test guesses offline: each guess costs a live
/// attempt, and the sharing device allows [PairingServer.maxAttempts] per
/// code. The device's WireGuard public key and the config it gets back are
/// tied to the session key with HMAC, so they can't be swapped in transit.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/pointycastle.dart' show KeyParameter, SecureRandom;
import 'package:pointycastle/random/fortuna_random.dart';
import 'package:pointycastle/srp/srp6_client.dart';
import 'package:pointycastle/srp/srp6_server.dart';
import 'package:pointycastle/srp/srp6_standard_groups.dart';
import 'package:pointycastle/srp/srp6_util.dart';
import 'package:pointycastle/srp/srp6_verifier_generator.dart';

import 'share_models.dart';

class PairingException implements Exception {
  const PairingException(this.message, {this.unreachable = false});
  final String message;

  /// Nothing answered at that address (so another one may still work).
  final bool unreachable;
  @override
  String toString() => message;
}

/// What a paired device gets: enough to build its WireGuard config.
class PairingGrant {
  const PairingGrant({
    required this.hostId,
    required this.hostName,
    required this.address,
    required this.port,
  });

  /// The sharing device's WireGuard public key.
  final String hostId;
  final String hostName;

  /// The device's tunnel address.
  final String address;

  /// The WireGuard port.
  final int port;

  Map<String, dynamic> toJson() => {'id': hostId, 'name': hostName, 'addr': address, 'port': port};

  static PairingGrant? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], name = j['name'], addr = j['addr'], port = j['port'];
    if (id is! String || name is! String || addr is! String || port is! int) return null;
    return PairingGrant(hostId: id, hostName: name, address: addr, port: port);
  }
}

/// SRP bits shared by both ends.
class _Srp {
  static const identity = 'irnet-share';
  static final group = SRP6StandardGroups.rfc5054_2048;
  static Uint8List get id => Uint8List.fromList(utf8.encode(identity));

  static SecureRandom random() {
    final seed = Random.secure();
    return FortunaRandom()..seed(KeyParameter(Uint8List.fromList(List.generate(32, (_) => seed.nextInt(256)))));
  }

  static String hex(BigInt v) => v.toRadixString(16);
  static BigInt? unhex(Object? v) => v is String && RegExp(r'^[0-9a-fA-F]{1,1024}$').hasMatch(v) ? BigInt.parse(v, radix: 16) : null;

  static List<int> keyBytes(BigInt key) {
    var h = key.toRadixString(16);
    if (h.length.isOdd) h = '0$h';
    return [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)];
  }

  /// HMAC-SHA256 of [text] with the session key, as hex.
  static String mac(BigInt key, String text) =>
      crypto.Hmac(crypto.sha256, keyBytes(key)).convert(utf8.encode(text)).toString();

  /// Compares MACs without leaking where they differ.
  static bool sameMac(String a, Object? b) {
    if (b is! String || a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// Newline-delimited JSON on a socket.
class _Lines {
  _Lines(this.socket) {
    _sub = socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) {
        if (line.length > 8192) {
          _fail('message too long');
          return;
        }
        if (_waiting != null && !_waiting!.isCompleted) {
          _waiting!.complete(line);
        } else {
          _queue.add(line);
        }
      },
      onError: (Object e) => _fail('$e'),
      onDone: () => _fail('connection closed'),
    );
  }

  final Socket socket;
  late final StreamSubscription<String> _sub;
  final _queue = <String>[];
  Completer<String>? _waiting;
  String? _error;

  void _fail(String why) {
    _error ??= why;
    final w = _waiting;
    if (w != null && !w.isCompleted) w.completeError(PairingException(why));
  }

  Future<Map<String, dynamic>> read(Duration timeout) async {
    final String line;
    if (_queue.isNotEmpty) {
      line = _queue.removeAt(0);
    } else {
      if (_error != null) throw PairingException(_error!);
      final w = _waiting = Completer<String>();
      line = await w.future.timeout(timeout, onTimeout: () => throw const PairingException('no answer'));
    }
    final json = jsonDecode(line);
    if (json is! Map) throw const PairingException('bad message');
    return json.cast<String, dynamic>();
  }

  void write(Map<String, dynamic> message) => socket.write('${jsonEncode(message)}\n');

  Future<void> close() async {
    await _sub.cancel();
    try {
      await socket.flush();
    } catch (_) {}
    socket.destroy();
  }
}

/// The sharing side: accepts pairings while a code is on screen.
class PairingServer {
  PairingServer({required this.onPaired, this.port = ShareNet.pairPort, this.onCodeChanged, String? code})
      : code = code ?? newCode();

  /// Adds the device (name, WireGuard public key) and returns its grant;
  /// throws a [PairingException] to refuse (no free address, say).
  final Future<PairingGrant> Function(String name, String publicKey) onPaired;

  /// Called when the code changes after too many wrong tries.
  final void Function(String code)? onCodeChanged;
  final int port;

  /// Wrong tries allowed per code before a new one is made.
  static const maxAttempts = 5;

  String code;
  int _failures = 0;
  ServerSocket? _server;
  bool _busy = false;
  final _paired = StreamController<String>.broadcast();

  /// Names of devices as they pair.
  Stream<String> get paired => _paired.stream;

  bool get isOpen => _server != null;

  /// The port actually listened on ([port] 0 picks one, for tests).
  int get boundPort => _server?.port ?? port;

  static String newCode([Random? random]) {
    final r = random ?? Random.secure();
    return List.generate(6, (_) => r.nextInt(10)).join();
  }

  Future<void> open() async {
    if (_server != null) return;
    _server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    _server!.listen(_handle, onError: (Object e) => debugPrint('Share pairing: $e'));
  }

  Future<void> close() async {
    final s = _server;
    _server = null;
    await s?.close();
  }

  void _rotate() {
    code = newCode();
    _failures = 0;
    onCodeChanged?.call(code);
  }

  Future<void> _handle(Socket socket) async {
    // One exchange at a time; others are turned away rather than queued.
    // Only devices on this hotspot or Wi-Fi may try a code at all.
    if (_busy || !isLocalPeer(socket.remoteAddress)) {
      socket.destroy();
      return;
    }
    _busy = true;
    final io = _Lines(socket);
    const step = Duration(seconds: 15);
    try {
      final hello = await io.read(step);
      if (hello['t'] != 'hello') throw const PairingException('unexpected message');
      final random = _Srp.random();
      final salt = Uint8List.fromList(List.generate(16, (_) => random.nextUint8()));
      final codeNow = code;
      final verifier = SRP6VerifierGenerator(group: _Srp.group, digest: SHA256Digest())
          .generateVerifier(salt, _Srp.id, Uint8List.fromList(utf8.encode(codeNow)));
      final srp = SRP6Server(group: _Srp.group, v: verifier, digest: SHA256Digest(), random: random);
      final b = srp.generateServerCredentials()!;
      io.write({'t': 'challenge', 'v': 1, 'salt': base64.encode(salt), 'B': _Srp.hex(b)});

      final proof = await io.read(step);
      final a = _Srp.unhex(proof['A']);
      final m1 = _Srp.unhex(proof['M1']);
      final name = proof['name'];
      final pub = proof['pub'];
      if (proof['t'] != 'proof' || a == null || m1 == null || name is! String || pub is! String) {
        throw const PairingException('unexpected message');
      }
      var ok = false;
      try {
        srp.calculateSecret(a);
        ok = srp.verifyClientEvidenceMessage(m1);
      } catch (_) {
        ok = false;
      }
      if (!ok) {
        _failures++;
        final left = maxAttempts - _failures;
        if (left <= 0) _rotate();
        io.write({'t': 'denied', 'left': left <= 0 ? 0 : left});
        return;
      }
      final m2 = srp.calculateServerEvidenceMessage()!;
      final key = srp.calculateSessionKey()!;
      final cleanName = name.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').trim();
      if (!_Srp.sameMac(_Srp.mac(key, 'device|$cleanName|$pub'), proof['mac']) &&
          !_Srp.sameMac(_Srp.mac(key, 'device|$name|$pub'), proof['mac'])) {
        throw const PairingException('the device details were altered');
      }
      if (!ShareNetKeys.isKey(pub)) throw const PairingException('bad device key');
      final grant = await onPaired(cleanName.isEmpty ? 'Device' : cleanName, pub);
      final cfg = jsonEncode(grant.toJson());
      io.write({'t': 'welcome', 'M2': _Srp.hex(m2), 'cfg': cfg, 'mac': _Srp.mac(key, 'grant|$cfg')});
      // The code is used up once a device pairs.
      _rotate();
      _paired.add(cleanName);
    } on PairingException catch (e) {
      debugPrint('Share pairing: $e');
      try {
        io.write({'t': 'error', 'message': e.message});
      } catch (_) {}
    } catch (e) {
      debugPrint('Share pairing failed: $e');
    } finally {
      await io.close();
      _busy = false;
    }
  }
}

/// WireGuard key check without importing the link parser here.
class ShareNetKeys {
  static bool isKey(String k) {
    try {
      return base64.decode(k).length == 32;
    } catch (_) {
      return false;
    }
  }
}

/// The paired device's side.
class PairingClient {
  const PairingClient({this.port = ShareNet.pairPort, this.timeout = const Duration(seconds: 15)});
  final int port;
  final Duration timeout;

  /// Pairs with the device at [host] using [code], as [name] with the
  /// WireGuard [publicKey]. Throws [PairingException] with a message for
  /// the user.
  /// [port]: where that device listens, if not [this.port] (from its QR
  /// code).
  Future<PairingGrant> pair(InternetAddress host, String code,
      {required String name, required String publicKey, int? port}) async {
    final Socket socket;
    try {
      socket = await Socket.connect(host, port ?? this.port, timeout: const Duration(seconds: 5));
    } catch (_) {
      throw PairingException(
          'Couldn\'t reach ${host.address}. Check that both devices are on the same hotspot or '
          'Wi-Fi and that the code is still showing.',
          unreachable: true);
    }
    final io = _Lines(socket);
    try {
      io.write({'t': 'hello', 'v': 1});
      final challenge = await io.read(timeout);
      if (challenge['t'] == 'error') throw PairingException('${challenge['message']}');
      final b = _Srp.unhex(challenge['B']);
      final saltText = challenge['salt'];
      if (challenge['t'] != 'challenge' || b == null || saltText is! String) {
        throw const PairingException('That device doesn\'t speak IRNet sharing.');
      }
      final salt = Uint8List.fromList(base64.decode(saltText));
      final srp = SRP6Client(group: _Srp.group, digest: SHA256Digest(), random: _Srp.random());
      final a = srp.generateClientCredentials(salt, _Srp.id, Uint8List.fromList(utf8.encode(code)))!;
      try {
        srp.calculateSecret(b);
      } catch (_) {
        throw const PairingException('The other device sent a bad pairing value.');
      }
      final m1 = srp.calculateClientEvidenceMessage()!;
      // The session key before the sharer has proved itself (pointycastle
      // only hands it out after M2); the sharer derives the same one.
      final keyEarly = SRP6Util.calculateKey(SHA256Digest(), _Srp.group.N, srp.S);
      io.write({
        't': 'proof',
        'A': _Srp.hex(a),
        'M1': _Srp.hex(m1),
        'name': name,
        'pub': publicKey,
        'mac': _Srp.mac(keyEarly, 'device|$name|$publicKey'),
      });
      final answer = await io.read(timeout);
      switch (answer['t']) {
        case 'denied':
          final left = answer['left'];
          throw PairingException(left is int && left > 0
              ? 'Wrong code. $left ${left == 1 ? 'try' : 'tries'} left.'
              : 'Wrong code. The other device made a new one: enter that.');
        case 'error':
          throw PairingException('${answer['message']}');
        case 'welcome':
          break;
        default:
          throw const PairingException('Unexpected answer from the other device.');
      }
      final m2 = _Srp.unhex(answer['M2']);
      if (m2 == null || !srp.verifyServerEvidenceMessage(m2)) {
        throw const PairingException('The other device couldn\'t prove it has the code. Pairing stopped.');
      }
      final key = srp.calculateSessionKey()!;
      final cfg = answer['cfg'];
      if (cfg is! String || !_Srp.sameMac(_Srp.mac(key, 'grant|$cfg'), answer['mac'])) {
        throw const PairingException('The answer was altered on the way. Pairing stopped.');
      }
      final grant = PairingGrant.fromJson(jsonDecode(cfg));
      if (grant == null || !ShareNetKeys.isKey(grant.hostId)) throw const PairingException('The answer was unreadable.');
      return grant;
    } on PairingException {
      rethrow;
    } on FormatException {
      throw const PairingException('The other device sent something unreadable.');
    } finally {
      await io.close();
    }
  }
}

/// A sharing device found on the local network.
class FoundShare {
  const FoundShare({
    required this.address,
    required this.hostId,
    required this.name,
    required this.port,
    required this.pairing,
  });
  final InternetAddress address;
  final String hostId;
  final String name;

  /// WireGuard port.
  final int port;

  /// A pairing code is showing on it right now.
  final bool pairing;
}

/// Answers "is the share X here?" on [ShareNet.discoveryPort] while sharing.
/// It answers only someone who already knows this share's id (a paired
/// device looking for its new address), or anyone while a pairing code is
/// showing, so the share isn't announced to the whole network.
class ShareResponder {
  ShareResponder({required this.hostId, required this.name, required this.port, this.discoveryPort = ShareNet.discoveryPort});

  final String hostId;
  final int discoveryPort;
  String name;
  int port;
  bool pairing = false;
  RawDatagramSocket? _socket;

  /// The port actually listened on ([discoveryPort] 0 picks one, for tests).
  int get boundPort => _socket?.port ?? discoveryPort;

  Future<void> start() async {
    if (_socket != null) return;
    final socket = _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort, reuseAddress: true);
    socket.broadcastEnabled = true;
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = socket.receive();
      if (d == null || d.data.length > 1024) return;
      try {
        final m = jsonDecode(utf8.decode(d.data));
        if (m is! Map || m['t'] != 'find' || !isLocalPeer(d.address)) return;
        final wanted = m['id'];
        if (wanted == hostId || (wanted == null && pairing)) {
          final reply = {'t': 'here', 'v': 1, 'id': hostId, 'name': name, 'wg': port, 'pairing': pairing};
          socket.send(utf8.encode(jsonEncode(reply)), d.address, d.port);
        }
      } catch (_) {}
    }, onError: (Object e) => debugPrint('Share discovery: $e'));
  }

  void stop() {
    _socket?.close();
    _socket = null;
  }
}

/// Looks for sharing devices: asks [targets] directly (the router, the
/// last known address) and the local network by broadcast.
class ShareFinder {
  const ShareFinder({this.discoveryPort = ShareNet.discoveryPort});
  final int discoveryPort;

  /// [hostId]: the share a paired device is looking for, or null for any
  /// device showing a pairing code.
  Future<List<FoundShare>> find({
    String? hostId,
    List<InternetAddress> targets = const [],
    Duration wait = const Duration(milliseconds: 1200),
  }) async {
    final found = <String, FoundShare>{};
    final done = Completer<void>();
    void onAnswer(RawDatagramSocket socket) {
      final d = socket.receive();
      if (d == null) return;
      try {
        final m = jsonDecode(utf8.decode(d.data));
        if (m is! Map || m['t'] != 'here') return;
        final id = m['id'], name = m['name'], wg = m['wg'];
        if (id is! String || name is! String || wg is! int) return;
        if (hostId != null && id != hostId) return;
        found.putIfAbsent(
            '${d.address.address}|$id',
            () => FoundShare(address: d.address, hostId: id, name: name, port: wg, pairing: m['pairing'] == true));
        // A paired device needs only its own share.
        if (hostId != null && !done.isCompleted) done.complete();
      } catch (_) {}
    }

    final message = utf8.encode(jsonEncode({'t': 'find', 'v': 1, if (hostId != null) 'id': hostId}));
    final destinations = <InternetAddress>{
      ...targets,
      InternetAddress('255.255.255.255'),
      ...await _subnetBroadcasts(),
    };
    // One socket per destination: Dart closes a socket after any error on
    // it, and a broadcast that can't go out (macOS without a route for it)
    // reports one, which would also lose the answers to the other sends.
    // Sends to a network that's down fail in listen, not at send().
    final sockets = <RawDatagramSocket, InternetAddress>{};
    for (final to in destinations) {
      RawDatagramSocket? opened;
      try {
        final socket = opened = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        socket.broadcastEnabled = true;
        socket.listen((event) {
          if (event == RawSocketEvent.read) onAnswer(socket);
        }, onError: (Object _) {});
        sockets[socket] = to;
      } catch (_) {
        opened?.close();
      }
    }
    if (sockets.isEmpty) return const [];
    // Twice, in case the first packets are lost on a busy network.
    for (var round = 0; round < 2; round++) {
      sockets.forEach((socket, to) {
        try {
          socket.send(message, to, discoveryPort);
        } catch (_) {}
      });
      await Future.any([done.future, Future<void>.delayed(wait ~/ 2)]);
      if (done.isCompleted) break;
    }
    for (final socket in sockets.keys) {
      socket.close();
    }
    return found.values.toList();
  }

  /// "x.y.z.255" for each private IPv4 address here (most home and hotspot
  /// networks are /24; the limited broadcast covers the rest).
  static Future<List<InternetAddress>> _subnetBroadcasts() async {
    try {
      final out = <InternetAddress>[];
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in i.addresses) {
          final parts = a.address.split('.');
          if (parts.length != 4 || !isPrivateIPv4(a.address)) continue;
          out.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }
}

/// A device on this hotspot or Wi-Fi (or this device itself): pairing and
/// discovery answer nobody else, such as a stranger reaching a phone's
/// public IPv6 address over mobile data.
bool isLocalPeer(InternetAddress a) {
  if (a.isLoopback || a.isLinkLocal) return true;
  if (a.type == InternetAddressType.IPv4) return isPrivateIPv4(a.address);
  // Unique local IPv6 (fc00::/7).
  return a.type == InternetAddressType.IPv6 && (a.rawAddress[0] & 0xfe) == 0xfc;
}

/// 10/8, 172.16/12 and 192.168/16.
bool isPrivateIPv4(String address) {
  final p = address.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((x) => x == null)) return false;
  return p[0] == 10 || (p[0] == 172 && p[1]! >= 16 && p[1]! <= 31) || (p[0] == 192 && p[1] == 168);
}
