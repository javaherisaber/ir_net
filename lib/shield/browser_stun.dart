import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart';

/// Gather one public, server-reflexive IPv4 candidate using a data-only peer.
class BrowserStun {
  RTCPeerConnection? _peer;
  final _result = Completer<String?>();

  Future<String?> measure() async {
    try {
      final peer = _peer = RTCPeerConnection(RTCConfiguration(
          iceServers: [
        RTCIceServer(urls: 'stun:stun.cloudflare.com:3478'.toJS),
      ].toJS));
      peer.onicecandidate = ((RTCPeerConnectionIceEvent event) {
        final c = event.candidate;
        if (_result.isCompleted) return;
        if (c == null) {
          _result.complete(null);
        } else if (c.type == 'srflx' && c.protocol == 'udp') {
          final ip = c.address;
          if (ip != null && !ip.contains(':') && !ip.endsWith('.local')) _result.complete(ip);
        }
      }).toJS;
      peer.createDataChannel('shield');
      await peer.setLocalDescription().toDart;
      return await _result.future;
    } catch (_) {
      return null;
    } finally {
      close();
    }
  }

  void close() {
    if (!_result.isCompleted) _result.complete(null);
    _peer?.close();
    _peer = null;
  }
}
