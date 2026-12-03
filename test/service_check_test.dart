import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/known_service.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/ui/leak_widgets.dart';
import 'package:ir_net/utils/service_checker.dart';

// The answers below are what the services sent in December 2026 from an
// Iranian line and from a German VPN exit.
void main() {
  const googlePage = ServiceProbe('https://gemini.google.com/', ProbeRule.google, method: 'HEAD');
  const googleApi = ServiceProbe('https://generativelanguage.googleapis.com/v1beta/models', ProbeRule.google);
  const claudeApp = ServiceProbe('https://claude.ai/', ProbeRule.webApp, method: 'HEAD');
  const anthropicApi = ServiceProbe('https://api.anthropic.com/v1/models', ProbeRule.keyedApi);
  const openaiApi = ServiceProbe('https://api.openai.com/v1/models', ProbeRule.keyedApi);

  ProbeResult read(ServiceProbe probe, ProbeAnswer answer) => ServiceChecker.read(probe, 'Svc', answer, ms: 120);

  group('reading answers', () {
    test('Google: its bare 403 page means sanctions; its APIs\' own JSON errors mean it let you in', () {
      final page = read(googleApi, const ProbeAnswer(403,
          reason: 'Forbidden',
          contentType: 'text/html; charset=utf-8',
          body: '<html><style>*{margin:0}</style><title>Error 403 (Forbidden)!!1</title><p><b>403.</b> '
              '<ins>That’s an error.</ins><p>Your client does not have permission to get URL '
              '<code>/v1beta/models</code> from this server. <ins>That’s all we know.</ins>'));
      expect(page.state, ServiceState.blocked);
      expect(page.failure!.title, 'Blocked for your location');
      expect(page.failure!.explanation, startsWith('Svc refuses where you appear to be.'));
      expect(page.failure!.detail, contains('Your client does not have permission'));
      expect(page.failure!.detail, isNot(contains('margin')), reason: 'markup and styles are dropped');

      // HEAD: no body, sometimes no content type either.
      expect(read(googlePage, const ProbeAnswer(403)).state, ServiceState.blocked);

      // Allowed callers: the page, a sign-in redirect, the API's own errors.
      expect(read(googlePage, const ProbeAnswer(200, contentType: 'text/html')).state, ServiceState.available);
      expect(
          read(googlePage, const ProbeAnswer(302, location: 'https://accounts.google.com/ServiceLogin?continue=x'))
              .state,
          ServiceState.available);
      expect(
          read(googleApi, const ProbeAnswer(403,
                  contentType: 'application/json; charset=utf-8',
                  body: '{"error": {"code": 403, "message": "Permission denied on the service.", '
                      '"status": "PERMISSION_DENIED"}}'))
              .state,
          ServiceState.available);
      expect(read(googleApi, const ProbeAnswer(401, contentType: 'application/json')).state, ServiceState.available);

      // Gemini's API in a country it doesn't serve.
      expect(
          read(googleApi, const ProbeAnswer(400,
                  contentType: 'application/json',
                  body: '{"error": {"code": 400, "message": "User location is not supported for the API use.", '
                      '"status": "FAILED_PRECONDITION"}}'))
              .state,
          ServiceState.blocked);
    });

    test('Claude\'s app sends unsupported regions away; a bot check still means the region passed', () {
      final away = read(claudeApp, const ProbeAnswer(302, location: 'https://claude.com/app-unavailable-in-region#_'));
      expect(away.state, ServiceState.blocked);
      expect(away.failure!.detail, contains('app-unavailable-in-region'));
      expect(read(claudeApp, const ProbeAnswer(403, challenge: true, contentType: 'text/html')).state,
          ServiceState.available);
      final refused = read(claudeApp, const ProbeAnswer(403, contentType: 'text/html'));
      expect(refused.state, ServiceState.blocked);
      expect(refused.failure!.title, 'Refused', reason: 'nothing says the region was the reason');
      expect(read(claudeApp, const ProbeAnswer(200)).state, ServiceState.available);
    });

    test('APIs: 401 without a key is fine; their 403 names the region', () {
      expect(read(anthropicApi, const ProbeAnswer(401, contentType: 'application/json')).state,
          ServiceState.available);
      final anthropic = read(anthropicApi, const ProbeAnswer(403,
          contentType: 'application/json', body: '{ "error": { "type": "forbidden", "message": "Request not allowed" } }'));
      expect(anthropic.state, ServiceState.blocked);
      expect(anthropic.failure!.title, 'Blocked for your location');
      final openai = read(openaiApi, const ProbeAnswer(403,
          contentType: 'application/json',
          body: '{"error": {"code": "unsupported_country_region_territory", "message": "Country, region, or '
              'territory not supported", "type": "request_forbidden"}}'));
      expect(openai.failure!.title, 'Blocked for your location');
      expect(read(openaiApi, const ProbeAnswer(403, contentType: 'text/html')).failure!.title, 'Refused');

      final down = read(openaiApi, const ProbeAnswer(503, reason: 'Service Unavailable'));
      expect(down.state, ServiceState.unreachable);
      expect(down.failure!.title, 'Server error (503)');
    });

    test('Iran\'s filtering page and 451 are refusals whatever the service', () {
      final filtered = read(googlePage, const ProbeAnswer(302, location: 'http://10.10.34.34/?type=Invalid Site'));
      expect(filtered.state, ServiceState.blocked);
      expect(filtered.failure!.kind, LeakFailureKind.filtered);
      expect(read(anthropicApi, const ProbeAnswer(451)).state, ServiceState.blocked);
    });
  });

  group('status', () {
    test('Cloudflare\'s trace says where the service sees you', () {
      final seen = SeenFrom.parseTrace('fl=930f40\nh=claude.ai\nip=2.179.164.204\nts=1796286632.000\n'
          'visit_scheme=https\nloc=IR\ntls=TLSv1.3\n');
      expect(seen!.ip, '2.179.164.204');
      expect(seen.countryCode, 'IR');
      expect(seen.isIran, isTrue);
      expect(SeenFrom.parseTrace('<html>error code: 1034</html>'), isNull);
    });

    test('one refusal blocks the service; being seen from Iran says why', () {
      ProbeResult ok(ServiceProbe p) => ProbeResult(p, ServiceState.available, ms: 90);
      expect(const ServiceStatus(KnownService.claude).state, ServiceState.checking);

      final fine = ServiceStatus(KnownService.claude,
          probes: [ok(claudeApp), ok(anthropicApi)], seen: const SeenFrom('45.76.91.5', 'DE'));
      expect(fine.state, ServiceState.available);
      expect(fine.failed, isFalse);
      expect(fine.failure, isNull);

      final api = ServiceChecker.read(anthropicApi, 'Claude', const ProbeAnswer(403, body: 'Request not allowed'));
      final partly = ServiceStatus(KnownService.claude, probes: [ok(claudeApp), api]);
      expect(partly.state, ServiceState.blocked);
      expect(partly.failure!.title, 'Blocked for your location');

      // Even when every address answers, an Iranian address is a leak.
      final iran = ServiceStatus(KnownService.chatgpt,
          probes: [ok(claudeApp), ok(openaiApi)], seen: const SeenFrom('2.179.164.204', 'IR'));
      expect(iran.state, ServiceState.blocked);
      expect(iran.failure!.title, 'Seen from Iran');
      expect(iran.failure!.explanation, startsWith('ChatGPT sees your Iranian address'));

      final timeout = ProbeResult(googlePage, ServiceState.unreachable, failure: LeakFailure.from(TimeoutException('x')));
      final slow = ServiceStatus(KnownService.gemini, probes: [timeout, ok(googleApi)]);
      expect(slow.state, ServiceState.unreachable);
      expect(slow.failure!.kind, LeakFailureKind.timeout);
    });

    test('the Overview line names a single problem and counts several', () {
      ServiceStatus service(KnownService s, ServiceState state) => ServiceStatus(s, probes: [
            ProbeResult(s.probes.first, state,
                failure: state == ServiceState.available ? null : LeakFailure.refused(s.shortName, 'HTTP 403')),
          ]);
      final sites = [LeakItem('https://a.example', status: LeakStatus.passed)];
      final allFine = [for (final s in KnownService.all) service(s, ServiceState.available)];
      expect(leakSummaryLine(sites, allFine), 'No leaks found');
      expect(leakSummaryLine(sites, const []), 'All sites reachable');
      expect(leakSummaryLine(sites, [const ServiceStatus(KnownService.gemini)]), 'Checking services…');
      expect(leakSummaryLine(sites, [service(KnownService.claude, ServiceState.blocked)]), 'Claude blocked · review');
      expect(leakSummaryLine([LeakItem('https://a.example', status: LeakStatus.failed)], allFine),
          '1 site unreachable · review');
      expect(
          leakSummaryLine([LeakItem('https://a.example', status: LeakStatus.failed)],
              [service(KnownService.google, ServiceState.blocked)]),
          '2 possible leaks · review');
      final counts = LeakCounts.from(sites, [...allFine.take(3), service(KnownService.google, ServiceState.blocked)]);
      expect((counts.reachable, counts.unreachable, counts.total), (4, 1, 5));
    });
  });

  group('ServiceChecker', () {
    late HttpServer server;
    final handlers = <String, Future<void> Function(HttpRequest)>{};
    final seen = <String>[];

    setUp(() async {
      handlers.clear();
      seen.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        seen.add('${r.method} ${r.uri.path}');
        final handle = handlers[r.uri.path];
        if (handle != null) {
          await handle(r);
        } else {
          r.response.statusCode = 404;
          await r.response.close();
        }
      });
    });
    tearDown(() => server.close(force: true));

    String url(String path) => 'http://127.0.0.1:${server.port}$path';

    test('checks every address and the trace, without following redirects', () async {
      handlers['/app'] = (r) async {
        r.response.statusCode = 302;
        r.response.headers.set('location', 'https://claude.com/app-unavailable-in-region#_');
        await r.response.close();
      };
      handlers['/api'] = (r) async {
        r.response.statusCode = 403;
        r.response.headers.contentType = ContentType.json;
        r.response.write('{ "error": { "type": "forbidden", "message": "Request not allowed" } }');
        await r.response.close();
      };
      handlers['/cdn-cgi/trace'] = (r) async {
        r.response.write('fl=1\nh=localhost\nip=2.179.164.204\nloc=IR\n');
        await r.response.close();
      };
      final service = KnownService(id: 'claude', name: 'Claude', url: url('/'), probes: [
        ServiceProbe(url('/app'), ProbeRule.webApp, method: 'HEAD'),
        ServiceProbe(url('/api'), ProbeRule.keyedApi),
      ], traceUrl: url('/cdn-cgi/trace'));

      final status = await ServiceChecker().check(service);
      expect(status.state, ServiceState.blocked);
      expect(status.seen!.countryCode, 'IR');
      expect([for (final p in status.probes) p.state], [ServiceState.blocked, ServiceState.blocked]);
      expect(status.probes.last.failure!.detail, contains('Request not allowed'));
      expect(status.probes.every((p) => p.ms != null), isTrue);
      expect(seen, unorderedEquals(['HEAD /app', 'GET /api', 'GET /cdn-cgi/trace']));
    });

    test('a dropped connection gets one more try; a real answer doesn\'t', () async {
      var drops = 1;
      handlers['/flaky'] = (r) async {
        if (drops-- > 0) {
          final socket = await r.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        r.response.statusCode = 401;
        await r.response.close();
      };
      handlers['/down'] = (r) async {
        r.response.statusCode = 503;
        await r.response.close();
      };
      final checker = ServiceChecker(retryDelay: Duration.zero);
      final flaky = await checker.probe(ServiceProbe(url('/flaky'), ProbeRule.keyedApi), 'Svc');
      expect(flaky.state, ServiceState.available);
      final down = await checker.probe(ServiceProbe(url('/down'), ProbeRule.keyedApi), 'Svc');
      expect(down.state, ServiceState.unreachable);
      expect(seen, ['GET /flaky', 'GET /flaky', 'GET /down']);
    });

    test('a service that never answers times out', () async {
      handlers['/hang'] = (r) => Completer<void>().future;
      final checker = ServiceChecker(timeout: const Duration(milliseconds: 300), retryDelay: Duration.zero);
      final result = await checker.probe(ServiceProbe(url('/hang'), ProbeRule.google, method: 'HEAD'), 'Svc');
      expect(result.state, ServiceState.unreachable);
      expect(result.failure!.kind, LeakFailureKind.timeout);
    });
  });

  group('ServiceMonitor', () {
    test('publishes each result, keeps the last verdict while re-checking, and reports leak flips', () async {
      final checker = _ScriptedChecker();
      var flips = 0;
      final monitor = ServiceMonitor(
        proxy: () => '127.0.0.1:8080',
        checker: checker,
        services: const [KnownService.gemini, KnownService.claude],
        onLeakChanged: () => flips++,
      );
      expect(monitor.value.map((s) => s.state), everyElement(ServiceState.checking));

      checker.verdict = ServiceState.blocked;
      await monitor.check();
      expect(monitor.value.map((s) => s.state), everyElement(ServiceState.blocked));
      expect(monitor.leaking, isTrue);
      expect(flips, 1);
      expect(checker.proxies, everyElement('127.0.0.1:8080'));

      // While the next check runs, the last verdict stays, marked refreshing.
      checker.verdict = ServiceState.available;
      checker.hold = Completer<void>();
      final running = monitor.check(maxAge: Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(monitor.value.every((s) => s.refreshing && s.state == ServiceState.blocked), isTrue);
      checker.hold!.complete();
      await running;
      expect(monitor.value.every((s) => !s.refreshing && s.state == ServiceState.available), isTrue);
      expect(monitor.leaking, isFalse);
      expect(flips, 2);
    });

    test('checks at most every interval, unless asked for a fresh one; one asked for mid-check follows it',
        () async {
      final checker = _ScriptedChecker();
      final monitor = ServiceMonitor(proxy: () => null, checker: checker, services: const [KnownService.gemini]);
      await monitor.check();
      await monitor.check();
      await monitor.check(maxAge: const Duration(seconds: 30));
      expect(checker.calls, 1, reason: 'the last check is fresh enough');

      await monitor.check(maxAge: Duration.zero);
      expect(checker.calls, 2);

      checker.hold = Completer<void>();
      final running = monitor.check(maxAge: Duration.zero);
      await Future<void>.delayed(Duration.zero);
      unawaited(monitor.check()); // throttled: ignored
      unawaited(monitor.check(maxAge: Duration.zero)); // the route may have changed: runs again after
      checker.hold!.complete();
      checker.hold = null;
      await running;
      expect(checker.calls, 4);
    });
  });
}

/// Answers every service with [verdict] on all of its addresses.
class _ScriptedChecker extends ServiceChecker {
  ServiceState verdict = ServiceState.available;
  Completer<void>? hold;
  int calls = 0;
  final proxies = <String?>[];

  @override
  Future<ServiceStatus> check(KnownService service, {String? proxy}) async {
    calls++;
    proxies.add(proxy);
    await hold?.future;
    return ServiceStatus(service, probes: [
      for (final p in service.probes)
        ProbeResult(p, verdict,
            ms: 100,
            failure: verdict == ServiceState.available ? null : LeakFailure.refused(service.shortName, 'HTTP 403')),
    ]);
  }
}
