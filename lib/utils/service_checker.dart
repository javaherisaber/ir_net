import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ir_net/data/known_service.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:rxdart/rxdart.dart';

/// One answer, as much of it as the rules read.
class ProbeAnswer {
  const ProbeAnswer(this.status,
      {this.reason = '', this.location, this.contentType = '', this.challenge = false, this.body = ''});

  final int status;
  final String reason;
  final String? location;

  /// Lower case; empty when there was none.
  final String contentType;

  /// Cloudflare asked for a browser check (cf-mitigated: challenge).
  final bool challenge;

  /// The start of the body (GET only).
  final String body;

  bool get isRedirect => status >= 300 && status < 400 && location != null;
  bool get isJson => contentType.contains('json');
}

/// Checks whether well-known services accept where you appear to be. Each
/// service refuses in its own way (see [ProbeRule]). Redirects aren't
/// followed: where a service sends you says enough.
class ServiceChecker {
  ServiceChecker({this.timeout = const Duration(seconds: 10), this.retryDelay = const Duration(seconds: 1)});

  final Duration timeout;

  /// A network error gets one more try after this: they come in bursts right
  /// after the VPN connects or the network changes.
  final Duration retryDelay;

  static const _bodyLimit = 8 * 1024;

  /// [proxy] is "host:port" (or "user:pass@host:port") or null for direct.
  Future<ServiceStatus> check(KnownService service, {String? proxy}) async {
    final trace = service.traceUrl;
    final seen = trace == null ? Future<SeenFrom?>.value() : seenFrom(trace, proxy: proxy);
    final probes = await Future.wait([for (final p in service.probes) probe(p, service.shortName, proxy: proxy)]);
    return ServiceStatus(service, probes: probes, seen: await seen, checkedAt: DateTime.now());
  }

  /// [service] names the service in a failure's explanation.
  Future<ProbeResult> probe(ServiceProbe probe, String service, {String? proxy}) async {
    var result = await _probeOnce(probe, service, proxy);
    if (result.state == ServiceState.unreachable && result.failure?.kind != LeakFailureKind.http) {
      await Future<void>.delayed(retryDelay);
      result = await _probeOnce(probe, service, proxy);
    }
    return result;
  }

  /// Where a service behind Cloudflare sees you from, or null when its trace
  /// can't be read.
  Future<SeenFrom?> seenFrom(String url, {String? proxy}) async {
    final client = _client(proxy);
    try {
      final answer = await _ask(client, 'GET', Uri.parse(url), bodyLimit: 2048).timeout(timeout);
      return answer.status == 200 ? SeenFrom.parseTrace(answer.body) : null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<ProbeResult> _probeOnce(ServiceProbe probe, String service, String? proxy) async {
    final client = _client(proxy);
    final watch = Stopwatch()..start();
    try {
      final limit = probe.method == 'HEAD' ? 0 : _bodyLimit;
      final answer = await _ask(client, probe.method, Uri.parse(probe.url), bodyLimit: limit).timeout(timeout);
      return read(probe, service, answer, ms: watch.elapsedMilliseconds);
    } catch (e) {
      return ProbeResult(probe, ServiceState.unreachable, failure: LeakFailure.from(e));
    } finally {
      client.close(force: true);
    }
  }

  HttpClient _client(String? proxy) {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = 'IRNet';
    client.findProxy = proxy == null ? (_) => 'DIRECT' : (_) => 'PROXY $proxy';
    return client;
  }

  static Future<ProbeAnswer> _ask(HttpClient client, String method, Uri uri, {required int bodyLimit}) async {
    final request = await client.openUrl(method, uri);
    request.followRedirects = false;
    final response = await request.close();
    final body = await _readBody(response, bodyLimit);
    String? header(String name) {
      final values = response.headers[name];
      return values == null || values.isEmpty ? null : values.first;
    }

    return ProbeAnswer(
      response.statusCode,
      reason: response.reasonPhrase,
      location: header(HttpHeaders.locationHeader),
      contentType: header(HttpHeaders.contentTypeHeader)?.toLowerCase() ?? '',
      challenge: header('cf-mitigated')?.toLowerCase() == 'challenge',
      body: body,
    );
  }

  static Future<String> _readBody(HttpClientResponse response, int limit) async {
    if (limit <= 0) {
      await response.drain<void>();
      return '';
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      final room = limit - bytes.length;
      bytes.addAll(chunk.length > room ? chunk.sublist(0, room) : chunk);
      if (bytes.length >= limit) break;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Reads [answer] by [probe]'s rule. [service] names the service in a
  /// failure's explanation.
  static ProbeResult read(ServiceProbe probe, String service, ProbeAnswer answer, {int? ms}) {
    ProbeResult refused({bool region = true, String? detail}) => ProbeResult(probe, ServiceState.blocked,
        ms: ms, failure: LeakFailure.refused(service, detail ?? _detail(answer), region: region));

    final location = answer.location;
    if (answer.isRedirect && location != null) {
      final next = Uri.parse(probe.url).resolve(location);
      if (LeakFailure.isFilterPage(next)) {
        return ProbeResult(probe, ServiceState.blocked, ms: ms, failure: LeakFailure.filtered(next));
      }
      if (_unavailablePage.hasMatch(location)) {
        return refused(detail: 'HTTP ${answer.status}: redirected to $location');
      }
    }
    if (answer.status == 451) return refused();
    // A bot check comes after the region check: the region was accepted.
    if (!answer.challenge) {
      switch (probe.rule) {
        case ProbeRule.google:
          if (answer.status == 403 && !answer.isJson) return refused();
          if (_unsupportedLocation.hasMatch(answer.body)) return refused();
        case ProbeRule.webApp:
        case ProbeRule.keyedApi:
          if (answer.status == 403) return refused(region: _regionRefusal.hasMatch(answer.body));
      }
    }
    if (answer.status >= 500) {
      return ProbeResult(probe, ServiceState.unreachable,
          ms: ms, failure: LeakFailure.http(answer.status, answer.reason));
    }
    return ProbeResult(probe, ServiceState.available, ms: ms);
  }

  /// Gemini's API: "User location is not supported for the API use."
  static final _unsupportedLocation = RegExp(r'location is not supported', caseSensitive: false);

  /// claude.ai → claude.com/app-unavailable-in-region, and similar pages.
  static final _unavailablePage =
      RegExp(r'unavailable-in-region|unsupported[-_]?(country|region)|not-available-in', caseSensitive: false);

  /// Anthropic's "Request not allowed", OpenAI's "unsupported_country_region_territory".
  static final _regionRefusal = RegExp(
      r'unsupported_country|request not allowed|not (supported|available) in your (country|region)',
      caseSensitive: false);

  static String _detail(ProbeAnswer answer) {
    final lines = ['HTTP ${answer.status}${answer.reason.isEmpty ? '' : ' ${answer.reason}'}'];
    if (answer.location != null) lines.add('Location: ${answer.location}');
    final text = _text(answer);
    if (text.isNotEmpty) lines.add(text);
    return lines.join('\n');
  }

  /// The body on one line: JSON as it is, HTML without its markup.
  static String _text(ProbeAnswer answer) {
    var text = answer.body;
    if (!answer.isJson) {
      text = text
          .replaceAll(RegExp(r'<(style|script)\b[^>]*>.*?</\1>', caseSensitive: false, dotAll: true), ' ')
          .replaceAll(RegExp(r'<[^>]*>'), ' ');
    }
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.length > 200 ? '${text.substring(0, 199)}…' : text;
  }
}

/// Keeps the well-known services' status current. A check runs at most every
/// [interval], or right away when a fresh one is asked for (the VPN or the
/// network changed, Site leaks opened, refresh).
class ServiceMonitor {
  ServiceMonitor({
    required this.proxy,
    ServiceChecker? checker,
    this.services = KnownService.all,
    this.interval = const Duration(minutes: 2),
    this.onLeakChanged,
  }) : checker = checker ?? ServiceChecker();

  /// The proxy IRNet's own requests take right now.
  final String? Function() proxy;
  final ServiceChecker checker;
  final List<KnownService> services;
  final Duration interval;

  /// Called when [leaking] flips.
  final void Function()? onLeakChanged;

  late final _statuses = BehaviorSubject<List<ServiceStatus>>.seeded([for (final s in services) ServiceStatus(s)]);

  Stream<List<ServiceStatus>> get statuses => _statuses.stream;
  List<ServiceStatus> get value => _statuses.value;

  /// A service refuses where you appear to be, or can't be reached.
  bool get leaking => value.any((s) => s.failed);

  DateTime? _lastStart;
  bool _running = false;
  bool _again = false;

  /// Checks every service unless the last check started less than [maxAge]
  /// ago ([interval] by default; zero always checks). A fresh check asked
  /// for while one runs follows it, so a route that changed halfway is seen.
  Future<void> check({Duration? maxAge}) async {
    final fresh = maxAge ?? interval;
    if (_running) {
      if (fresh == Duration.zero) _again = true;
      return;
    }
    final last = _lastStart;
    if (last != null && fresh > Duration.zero && DateTime.now().difference(last) < fresh) return;
    _running = true;
    try {
      do {
        _again = false;
        _lastStart = DateTime.now();
        await _checkAll();
      } while (_again);
    } finally {
      _running = false;
    }
  }

  Future<void> _checkAll() async {
    _publish([for (final s in value) s.copyWith(refreshing: true)]);
    final via = proxy();
    await Future.wait([
      for (final service in services)
        checker.check(service, proxy: via).then((status) {
          _publish([for (final s in value) s.service.id == service.id ? status : s]);
        }),
    ]);
  }

  void _publish(List<ServiceStatus> statuses) {
    if (_statuses.isClosed) return;
    final was = leaking;
    _statuses.add(statuses);
    if (leaking != was) onLeakChanged?.call();
  }

  Future<void> dispose() => _statuses.close();
}
