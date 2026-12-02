import 'dart:async';
import 'dart:io';

import '../data/leak_item.dart';
import 'speed_engine.dart';
import 'speed_server.dart';

/// Why a speed test (or one phase of it) failed, for the user: [title]
/// names it, [message] says what it means and what to try, [detail] is the
/// technical error.
class SpeedTestFailure {
  const SpeedTestFailure(this.title, this.message, [this.detail]);

  final String title;
  final String message;
  final String? detail;

  /// From an error while testing against [server]. [proxy] is the proxy the
  /// test went through, to tell its failures from the server's.
  factory SpeedTestFailure.from(Object error, {SpeedServer? server, String? proxy, String? phase}) {
    final who = server == null ? 'The server' : '${server.sponsor} (${server.displayHost})';
    final during = phase == null ? '' : ' during the $phase test';
    final detail = _detail(error);

    if (error is SpeedTestNoData) {
      return SpeedTestFailure('No data came through',
          'The ${error.phase} test got nothing from $who in ${error.waited.inSeconds} s. The connection may be '
              'blocked or too slow; try another server.',
          detail);
    }
    if (error is SpeedTestBadAnswer) {
      return SpeedTestFailure('Not a speed test server', '$who answered with something else. Pick another server.',
          detail);
    }
    if (error is SpeedTestHttpError) {
      final status = error.status;
      if (status == 403 || status == 451) {
        return SpeedTestFailure('Refused ($status)',
            '$who refused the test$during. Some servers only accept visitors from their own network or country.',
            detail);
      }
      if (status == 429) {
        return SpeedTestFailure('Too many tests (429)', '$who is rate-limiting this address. Wait a bit, or pick '
            'another server.', detail);
      }
      if (status == 301 || status == 302 || status == 307 || status == 308) {
        return SpeedTestFailure('Redirected ($status)', '$who sent the test elsewhere$during. Pick another server.',
            detail);
      }
      return SpeedTestFailure('Server error ($status)',
          '$who answered with an error$during. It may be overloaded or broken; pick another server.', detail);
    }
    if (error is HttpException && error.message.toLowerCase().contains('proxy')) {
      return SpeedTestFailure('The VPN couldn\'t reach the server',
          'IRNet\'s VPN proxy couldn\'t open a connection to $who. The VPN may be down, or the server unreachable '
              'from its exit; try another server.',
          detail);
    }
    if (proxy != null && _isProxyItself(error, proxy)) {
      return SpeedTestFailure('The VPN\'s proxy isn\'t answering',
          'Nothing answered at $proxy, the proxy IRNet\'s requests go through. Reconnect the VPN and try again.',
          detail);
    }

    final leak = LeakFailure.from(error);
    switch (leak.kind) {
      case LeakFailureKind.dns:
        return SpeedTestFailure('Couldn\'t find the server',
            '${server?.displayHost ?? 'Its name'} didn\'t resolve. DNS may be blocked, or the server is gone; '
                'pick another server.',
            detail);
      case LeakFailureKind.timeout:
        return SpeedTestFailure('Timed out', '$who didn\'t answer in time$during. The connection may be filtered or '
            'very slow.', detail);
      case LeakFailureKind.reset:
        return SpeedTestFailure('Connection cut',
            'The connection to $who was reset$during, typical of filtering or an unstable VPN.', detail);
      case LeakFailureKind.refused:
        return SpeedTestFailure('Connection refused', '$who refused the connection. Pick another server.', detail);
      case LeakFailureKind.network:
        return SpeedTestFailure('No network', 'The network couldn\'t reach $who. Check the internet connection.',
            detail);
      case LeakFailureKind.tls:
        return SpeedTestFailure('Secure connection failed',
            'The TLS handshake with $who failed. Something in the path may be intercepting the connection.', detail);
      default:
        return SpeedTestFailure('Test failed', '$who couldn\'t be tested$during.', detail);
    }
  }

  /// Connecting to the proxy itself failed. Through a proxy every
  /// connection goes to it, so a refused or timed-out connect is the proxy's
  /// (the error's port is the local one, so only the address tells).
  static bool _isProxyItself(Object error, String proxy) {
    if (error is! SocketException) return false;
    final address = proxy.substring(proxy.lastIndexOf('@') + 1);
    final colon = address.lastIndexOf(':');
    final host = address.substring(0, colon < 0 ? address.length : colon).replaceAll(RegExp(r'[\[\]]'), '');
    final target = error.address;
    final loopbackName = host == 'localhost' || (InternetAddress.tryParse(host)?.isLoopback ?? false);
    final atProxy = target == null
        ? error.message.contains('host: $host')
        : target.address == host || target.host == host || (loopbackName && target.isLoopback);
    if (!atProxy) return false;
    final code = error.osError?.errorCode;
    final text = '${error.message} ${error.osError?.message ?? ''}'.toLowerCase();
    return const {61, 111, 10061, 60, 110, 10060}.contains(code) ||
        text.contains('refused') ||
        text.contains('timed out');
  }

  static String _detail(Object error) {
    final text = error is TimeoutException ? 'No answer in time' : error.toString().trim();
    return text.length > 240 ? '${text.substring(0, 237)}…' : text;
  }

  @override
  String toString() => '$title: $message';
}
