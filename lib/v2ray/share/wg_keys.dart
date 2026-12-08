/// WireGuard keys for VPN sharing, in pure Dart.
///
/// X25519 per RFC 7748. It only derives the public key of a private key made
/// on this device, so it doesn't need to be constant-time.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// A WireGuard key pair, both keys base64 like `wg genkey` / `wg pubkey`.
class WgKeyPair {
  const WgKeyPair(this.privateKey, this.publicKey);
  final String privateKey;
  final String publicKey;
}

class WgKeys {
  WgKeys._();

  static final _p = (BigInt.one << 255) - BigInt.from(19);
  static final _a24 = BigInt.from(121665);
  static final _basePoint = Uint8List(32)..[0] = 9;

  /// A fresh key pair from [random] (a secure one by default).
  static WgKeyPair generate([Random? random]) {
    final r = random ?? Random.secure();
    final key = Uint8List.fromList(List.generate(32, (_) => r.nextInt(256)));
    // Clamped, as `wg genkey` writes it.
    key[0] &= 248;
    key[31] &= 127;
    key[31] |= 64;
    final private = base64.encode(key);
    return WgKeyPair(private, publicKeyOf(private));
  }

  /// The public key of a base64 private key.
  static String publicKeyOf(String privateKey) => base64.encode(x25519(base64.decode(privateKey), _basePoint));

  /// Whether [key] is a WireGuard key: 32 bytes in base64.
  static bool isKey(String key) {
    try {
      return base64.decode(key).length == 32;
    } catch (_) {
      return false;
    }
  }

  /// RFC 7748 X25519: the u-coordinate of [scalar] times the point [u].
  static Uint8List x25519(List<int> scalar, List<int> u) {
    if (scalar.length != 32 || u.length != 32) throw ArgumentError('X25519 takes 32-byte values');
    final k = Uint8List.fromList(scalar);
    k[0] &= 248;
    k[31] &= 127;
    k[31] |= 64;
    final kk = _decode(k);
    final uu = Uint8List.fromList(u)..[31] &= 127;
    final x1 = _decode(uu) % _p;
    var x2 = BigInt.one, z2 = BigInt.zero, x3 = x1, z3 = BigInt.one;
    var swap = 0;
    for (var t = 254; t >= 0; t--) {
      final bit = ((kk >> t) & BigInt.one).toInt();
      swap ^= bit;
      if (swap == 1) {
        var tmp = x2;
        x2 = x3;
        x3 = tmp;
        tmp = z2;
        z2 = z3;
        z3 = tmp;
      }
      swap = bit;
      final a = (x2 + z2) % _p;
      final aa = (a * a) % _p;
      final b = (x2 - z2) % _p;
      final bb = (b * b) % _p;
      final e = (aa - bb) % _p;
      final c = (x3 + z3) % _p;
      final d = (x3 - z3) % _p;
      final da = (d * a) % _p;
      final cb = (c * b) % _p;
      final sum = (da + cb) % _p;
      final diff = (da - cb) % _p;
      x3 = (sum * sum) % _p;
      z3 = (x1 * ((diff * diff) % _p)) % _p;
      x2 = (aa * bb) % _p;
      z2 = (e * ((aa + _a24 * e) % _p)) % _p;
    }
    if (swap == 1) {
      x2 = x3;
      z2 = z3;
    }
    return _encode((x2 * z2.modPow(_p - BigInt.two, _p)) % _p);
  }

  static BigInt _decode(List<int> bytes) {
    var r = BigInt.zero;
    for (var i = bytes.length - 1; i >= 0; i--) {
      r = (r << 8) | BigInt.from(bytes[i]);
    }
    return r;
  }

  static Uint8List _encode(BigInt value) {
    final out = Uint8List(32);
    var v = value;
    final mask = BigInt.from(0xff);
    for (var i = 0; i < 32; i++) {
      out[i] = (v & mask).toInt();
      v >>= 8;
    }
    return out;
  }
}
