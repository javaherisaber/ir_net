// The speed test: server list parsing, the maths, error messages, the
// engine against local fake speed servers, and the bloc end to end through
// a CONNECT proxy. Plain `test`s: widget tests replace dart:io's networking.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_failure.dart';
import 'package:ir_net/speedtest/speed_math.dart';
import 'package:ir_net/speedtest/speed_server.dart';
import 'package:ir_net/utils/firebase.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Short phases so the suite stays quick.
const fast = SpeedTestConfig(
  pingCount: 5,
  downloadConnections: 3,
  uploadConnections: 2,
  downloadDuration: Duration(milliseconds: 1200),
  uploadDuration: Duration(milliseconds: 1200),
  downloadGrace: Duration(milliseconds: 300),
  uploadGrace: Duration(milliseconds: 300),
  firstByteTimeout: Duration(seconds: 3),
  connectTimeout: Duration(seconds: 3),
  requestTimeout: Duration(seconds: 3),
  probeTimeout: Duration(seconds: 2),
  downloadChunk: 4 << 20,
  uploadChunk: 2 << 20,
  streamStagger: Duration(milliseconds: 20),
  tick: Duration(milliseconds: 100),
);

/// speedtest.net's answer, as it comes (strings for numbers and all).
const ooklaList = '''
[
  {"url":"http://speedtest1.irancell.ir:8080/speedtest/upload.php","lat":"35.6892","lon":"51.3890",
   "distance":82,"name":"Tehran","country":"Iran","cc":"IR","sponsor":"Irancell","id":"4317",
   "preferred":0,"https_functional":1,"host":"speedtest1.irancell.ir.prod.hosts.ooklaserver.net:8080"},
  {"url":"http://speedtest1.pishgaman.net:8080/speedtest/upload.php","lat":"35.6892","lon":"51.3890",
   "distance":82,"name":"Tehran","country":"Iran","cc":"IR","sponsor":"PISHGAMAN","id":"32500",
   "https_functional":1,"host":"speedtest1.pishgaman.net:8080"},
  {"url":"http://old.example:8080/speedtest/upload.php","name":"Qom","country":"Iran","cc":"IR",
   "sponsor":"Plain HTTP only","id":"9","https_functional":0,"host":"old.example:8080"},
  {"url":"http://speedtest1.irancell.ir:8080/speedtest/upload.php","sponsor":"Irancell","id":"4317",
   "https_functional":1,"host":"speedtest1.irancell.ir.prod.hosts.ooklaserver.net:8080"}
]''';

/// A local speed server with Ookla's and Cloudflare's endpoints.
class FakeSpeedSite {
  /// "METHOD host path" for every request.
  final requests = <String>[];

  /// Remote ports per path: one per TCP connection.
  final ports = <String, Set<int>>{};
  String list = '[]';
  int listStatus = 200;

  /// Host names (without port) that answer 500 to everything.
  final broken = <String>{};

  /// Host names whose /download answers 500 (the rest works).
  final noDownload = <String>{};

  /// Host names whose /hello is slow.
  final slow = <String, Duration>{};

  /// Answers /hello with a web page instead.
  final liars = <String>{};

  /// Per connection: [chunk] bytes, then [pause].
  int chunk = 32 * 1024;
  Duration pause = const Duration(milliseconds: 5);

  /// Sends downloads at this many bytes a second per connection instead
  /// (0: [pause] paces them). On schedule, so a late timer is caught up.
  int downloadRate = 0;
  int downloaded = 0;

  /// Reads uploads at this many bytes a second per connection (0: as fast
  /// as they come). A pause per read wouldn't do: one read takes whatever
  /// the socket holds, megabytes on loopback.
  int uploadRate = 0;
  int uploaded = 0;

  /// (time, bytes so far) as the server sent or read them, on [clock]: what
  /// the "line" actually carried, which a busy machine makes slower or
  /// burstier than the rate asked for.
  final clock = Stopwatch()..start();
  final downloadLog = <(Duration, int)>[];
  final uploadLog = <(Duration, int)>[];

  /// Mbps the server moved between [from] and [to], from [log].
  static double mbpsBetween(List<(Duration, int)> log, Duration from, Duration to) {
    int at(Duration t) {
      var bytes = 0;
      for (final (time, total) in log) {
        if (time > t) break;
        bytes = total;
      }
      return bytes;
    }

    return mbps((at(to) - at(from)) / ((to - from).inMicroseconds / 1e6));
  }

  final _random = Uint8List.fromList(List.generate(64 * 1024, (i) => Random(i).nextInt(256)));

  Future<void> handle(HttpRequest r) async {
    final host = (r.headers.value(HttpHeaders.hostHeader) ?? '').toLowerCase();
    requests.add('${r.method} $host ${r.uri.path}');
    ports.putIfAbsent(r.uri.path, () => <int>{}).add(r.connectionInfo!.remotePort);
    final res = r.response;
    try {
      if (broken.contains(host)) {
        res.statusCode = 500;
        await r.drain<void>();
        return await res.close();
      }
      switch (r.uri.path) {
        case '/api/js/servers':
          res.statusCode = listStatus;
          res.headers.contentType = ContentType.json;
          res.write(list);
        case '/hello':
          final delay = slow[host];
          if (delay != null) await Future<void>.delayed(delay);
          res.write(liars.contains(host) ? '<html>Welcome</html>' : 'hello 2.11 (2.11.7) fake');
        case '/cdn-cgi/trace':
          res.write('fl=1\nh=speed.cloudflare.com\ncolo=FRA\nloc=DE\n');
        case '/download' || '/__down':
          if (noDownload.contains(host)) {
            res.statusCode = 500;
            return await res.close();
          }
          final size = int.parse(r.uri.queryParameters['size'] ?? r.uri.queryParameters['bytes'] ?? '0');
          res.contentLength = size;
          var sent = 0;
          final watch = Stopwatch()..start();
          while (sent < size) {
            final n = min(chunk, size - sent);
            res.add(Uint8List.sublistView(_random, 0, n));
            await res.flush();
            sent += n;
            downloaded += n;
            downloadLog.add((clock.elapsed, downloaded));
            if (downloadRate > 0) {
              final due = Duration(microseconds: sent * 1000000 ~/ downloadRate);
              if (due > watch.elapsed) await Future<void>.delayed(due - watch.elapsed);
            } else if (pause > Duration.zero) {
              await Future<void>.delayed(pause);
            }
          }
        case '/upload' || '/__up':
          var n = 0;
          final watch = Stopwatch()..start();
          await for (final data in r) {
            n += data.length;
            uploaded += data.length;
            uploadLog.add((clock.elapsed, uploaded));
            if (uploadRate > 0) {
              final due = Duration(microseconds: n * 1000000 ~/ uploadRate);
              if (due > watch.elapsed) await Future<void>.delayed(due - watch.elapsed);
            }
          }
          res.write('size=$n');
        default:
          res.statusCode = 404;
      }
      await res.close();
    } catch (_) {
      // The client hung up (end of a phase).
    }
  }
}

void main() {
  group('servers', () {
    test('speedtest.net\'s list: HTTPS servers, names, places, no repeats', () {
      final servers = SpeedServer.listFromOokla(jsonDecode(ooklaList));
      expect(servers.map((s) => s.sponsor), ['Irancell', 'PISHGAMAN'], reason: 'no HTTPS, and repeats, dropped');
      final irancell = servers.first;
      expect(irancell.host, 'speedtest1.irancell.ir.prod.hosts.ooklaserver.net:8080');
      expect(irancell.displayHost, 'speedtest1.irancell.ir:8080', reason: 'its own name, not the alias');
      expect(irancell.place, 'Tehran, Iran');
      expect(irancell.countryCode, 'IR');
      expect(irancell.distanceKm, 82);
      expect(irancell.lat, closeTo(35.69, 0.01));
      expect(irancell.base.toString(), 'https://speedtest1.irancell.ir.prod.hosts.ooklaserver.net:8080');
      expect(irancell.downloadUri(1000, 'n').path, '/download');
      expect(irancell.downloadUri(1000, 'n').queryParameters['size'], '1000');
      expect(irancell.uploadUri('n').path, '/upload');
      expect(irancell.pingUri('n').path, '/hello');
      expect(() => SpeedServer.listFromOokla({'error': 'x'}), throwsFormatException);
    });

    test('Cloudflare is named after the edge that answered', () {
      const cf = SpeedServer.cloudflare;
      expect(cf.downloadUri(5, 'n').toString(), startsWith('https://speed.cloudflare.com/__down?bytes=5'));
      expect(cf.uploadUri('n').path, '/__up');
      final fra = cf.withEdge('FRA');
      expect(fra.place, 'Frankfurt (FRA), Germany');
      expect(fra.countryCode, 'DE');
      expect(fra, cf, reason: 'still the same server');
      expect(cf.withEdge('XYZ').place, 'Edge XYZ');
    });

    test('kept in preferences as JSON', () {
      final s = SpeedServer.listFromOokla(jsonDecode(ooklaList)).first;
      final back = SpeedServer.fromJson(jsonDecode(jsonEncode(s.toJson())))!;
      expect(back, s);
      expect(back.displayHost, s.displayHost);
      expect(back.place, s.place);
      expect(back.distanceKm, 82);
      final result = SpeedTestResult(
          at: DateTime(2026, 12, 2, 14, 5), server: s, ping: 23.4, jitter: 2.1, download: 48.2, bytes: 1000, via: 'VPN');
      final r = SpeedTestResult.fromJson(jsonDecode(jsonEncode(result.toJson())))!;
      expect(r.download, 48.2);
      expect(r.upload, isNull);
      expect(r.complete, isFalse);
      expect(r.at, DateTime(2026, 12, 2, 14, 5));
      expect(r.server.sponsor, 'Irancell');
    });
  });

  group('maths', () {
    test('ping is the fastest round trip, jitter the average change between them', () {
      final stats = LatencyStats.of([30, 34, 31, 40, 30])!;
      expect(stats.ping, 30);
      expect(stats.jitter, (4 + 3 + 9 + 10) / 4);
      expect(LatencyStats.of([25])!.jitter, 0);
      expect(LatencyStats.of([]), isNull);
    });

    test('the ramp-up is left out of the speed', () {
      final meter = ThroughputMeter(grace: const Duration(seconds: 1), window: const Duration(milliseconds: 500));
      Duration ms(int v) => Duration(milliseconds: v);
      // A slow first second (TCP ramping up), then 1 MB every 100 ms = 80 Mbps.
      for (var t = 100; t <= 1000; t += 100) {
        meter.add(10000, ms(t));
        meter.mark(ms(t));
      }
      expect(meter.graceOver, isFalse, reason: 'grace counts from the first byte');
      for (var t = 1100; t <= 3000; t += 100) {
        meter.add(1000000, ms(t));
        meter.mark(ms(t));
      }
      expect(meter.graceOver, isTrue);
      expect(meter.result(ms(3000)), closeTo(80, 1));
      expect(meter.current(ms(3000)), closeTo(80, 1));
      expect(meter.totalBytes, 100000 + 20 * 1000000);
    });

    test('a test too short for a grace period still has a speed', () {
      final meter = ThroughputMeter(grace: const Duration(seconds: 5));
      meter.add(1000000, const Duration(milliseconds: 100));
      meter.mark(const Duration(milliseconds: 100));
      expect(meter.result(const Duration(milliseconds: 1100)), closeTo(8, 0.01));
      expect(ThroughputMeter(grace: Duration.zero).result(const Duration(seconds: 1)), isNull);
    });

    test('the gauge reads like speedtest.net\'s', () {
      expect(gaugeFraction(0), 0);
      expect(gaugeFraction(-3), 0);
      expect(gaugeFraction(double.nan), 0);
      expect(gaugeFraction(10), closeTo(3 / 9, 1e-9));
      expect(gaugeFraction(100), closeTo(6 / 9, 1e-9));
      expect(gaugeFraction(7.5), closeTo((2 + 0.5) / 9, 1e-9));
      expect(gaugeFraction(5000), 1);
      var last = 0.0;
      for (var v = 0.1; v < 1200; v *= 1.3) {
        final f = gaugeFraction(v);
        expect(f, greaterThanOrEqualTo(last));
        last = f;
      }
      expect(formatMbps(0.854), '0.85');
      expect(formatMbps(48.24), '48.2');
      expect(formatMbps(312.6), '313');
      expect(formatMbps(null), '—');
      expect(formatLatency(4.46), '4.5');
      expect(formatLatency(23.4), '23');
    });
  });

  group('errors say what happened', () {
    const server = SpeedServer(
        kind: SpeedServerKind.ookla, id: '1', sponsor: 'Irancell', city: 'Tehran', country: 'Iran', host: 'st.example:8080');

    test('per cause', () {
      expect(SpeedTestFailure.from(const SocketException("Failed host lookup: 'st.example'"), server: server).title,
          'Couldn\'t find the server');
      expect(SpeedTestFailure.from(const SpeedTestHttpError(500, 'Internal Server Error'), server: server).title,
          'Server error (500)');
      expect(SpeedTestFailure.from(const SpeedTestHttpError(403, ''), server: server).title, 'Refused (403)');
      expect(SpeedTestFailure.from(TimeoutException('x'), server: server, phase: 'download').message,
          contains('during the download test'));
      expect(SpeedTestFailure.from(const SpeedTestNoData('upload', Duration(seconds: 12)), server: server).message,
          contains('upload test got nothing from Irancell (st.example:8080) in 12 s'));
      expect(SpeedTestFailure.from(const HandshakeException('CERTIFICATE_VERIFY_FAILED')).title,
          'Secure connection failed');
      expect(SpeedTestFailure.from(const SocketException('x', osError: OSError('Connection reset by peer', 54))).title,
          'Connection cut');
    });

    test('the VPN\'s proxy is told apart from the server', () {
      final down = SpeedTestFailure.from(
          SocketException('Connection refused',
              // The port Dart reports is the local one.
              osError: const OSError('Connection refused', 61), address: InternetAddress.loopbackIPv4, port: 56224),
          server: server,
          proxy: '127.0.0.1:10809');
      expect(down.title, 'The VPN\'s proxy isn\'t answering');
      expect(down.message, contains('127.0.0.1:10809'));
      expect(
          SpeedTestFailure.from(const HttpException('Proxy failed to establish tunnel (502 Bad Gateway)'),
                  server: server, proxy: '127.0.0.1:10809')
              .title,
          'The VPN couldn\'t reach the server');
    });
  });

  group('engine, direct', () {
    late HttpServer http;
    late FakeSpeedSite site;

    setUp(() async {
      site = FakeSpeedSite();
      http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      http.listen(site.handle);
    });
    tearDown(() => http.close(force: true));

    SpeedServer local({String name = 'Local'}) => SpeedServer(
          kind: SpeedServerKind.ookla,
          id: name,
          sponsor: name,
          city: 'Loopback',
          country: '',
          host: '127.0.0.1:${http.port}',
          secure: false,
        );

    SpeedTestEngine engine([SpeedTestConfig config = fast]) =>
        SpeedTestEngine(config: config, listUrl: 'http://127.0.0.1:${http.port}/api/js/servers', secureServers: false);

    test('fetches the list near the exit, or a search', () async {
      site.list = ooklaList;
      final servers = await engine().fetchServers(search: 'Tehran', limit: 5);
      expect(servers, hasLength(2));
      expect(servers.first.secure, isFalse, reason: 'tests use plain HTTP');
      expect(site.requests.single, startsWith('GET 127.0.0.1:${http.port} /api/js/servers'));
      site.list = '<html>blocked</html>';
      await expectLater(engine().fetchServers(), throwsA(isA<SpeedTestBadAnswer>()));
      site.listStatus = 503;
      await expectLater(engine().fetchServers(), throwsA(isA<SpeedTestHttpError>()));
    });

    test('probes pick out servers that don\'t answer like speed servers', () async {
      final ok = local(name: 'ok');
      // Same server under another name, broken.
      final broken = SpeedServer(
          kind: SpeedServerKind.ookla,
          id: 'broken',
          sponsor: 'broken',
          city: '',
          country: '',
          host: 'localhost:${http.port}',
          secure: false);
      site.broken.add('localhost:${http.port}');
      final probes = await engine().probeAll([broken, ok]);
      expect(probes.first.server, ok, reason: 'answering servers first');
      expect(probes.first.latency, greaterThan(0));
      expect(probes.last.ok, isFalse);
      expect(probes.last.error, isA<SpeedTestHttpError>());

      site.liars.add('127.0.0.1:${http.port}');
      final liar = await engine().probe(ok);
      expect(liar.ok, isFalse);
      expect(liar.error, isA<SpeedTestBadAnswer>());
    });

    test('ping and jitter come from one warm connection', () async {
      final seen = <double>[];
      final stats = await engine().measureLatency(local(), onSample: (ms, i) => seen.add(ms));
      expect(seen, hasLength(fast.pingCount));
      expect(stats.samples, seen);
      expect(stats.ping, seen.reduce(min));
      expect(stats.lost, 0);
      expect(site.requests.where((r) => r.endsWith('/hello')), hasLength(fast.pingCount + 1), reason: 'plus warm-up');
      expect(site.ports['/hello'], hasLength(1), reason: 'one connection, so no handshake in the samples');
    });

    test('download measures what arrives, over several connections', () async {
      // 32 KB every 5 ms per connection: at most ~52 Mbps each.
      final progress = <ThroughputProgress>[];
      final result = await engine().download(local(), onProgress: progress.add);
      expect(result.mbps, greaterThan(5));
      expect(result.mbps, lessThan(3 * 53), reason: 'can\'t beat what the server sends');
      expect(result.bytes, greaterThan(0));
      expect(site.ports['/download']!.length, greaterThanOrEqualTo(fast.downloadConnections));
      expect(progress.first.connecting || progress.first.bytes > 0, isTrue);
      expect(progress.last.progress, 1);
      expect(result.series, isNotEmpty);
    });

    /// Runs [phase] and returns its result with the window it measured
    /// (from the end of the ramp-up to the last report), on the site's clock.
    Future<(ThroughputResult, Duration, Duration)> measured(
        Future<ThroughputResult> Function(void Function(ThroughputProgress) onProgress) phase,
        Duration grace) async {
      Duration? first;
      var last = Duration.zero;
      final result = await phase((p) {
        final now = site.clock.elapsed;
        if (!p.connecting) first ??= now;
        last = now;
      });
      return (result, first! + grace, last);
    }

    // These two compare the engine with what the server actually moved while
    // it measured, not with the rate the server was asked for: on a busy
    // machine the server's timers run late, so the line runs slower than
    // asked, or catches up in bursts faster than it. Either way the engine
    // should report what really went through.

    test('a throttled line reads at its pace, not its burst', () async {
      // 4 MB/s per connection, two connections: 67 Mbps asked for.
      site
        ..downloadRate = 4 << 20
        ..chunk = 64 * 1024;
      const config = SpeedTestConfig(
        downloadConnections: 2,
        downloadDuration: Duration(milliseconds: 2000),
        downloadGrace: Duration(milliseconds: 500),
        firstByteTimeout: Duration(seconds: 3),
        requestTimeout: Duration(seconds: 3),
        downloadChunk: 1 << 30,
        streamStagger: Duration.zero,
        tick: Duration(milliseconds: 100),
      );
      final (result, from, to) =
          await measured((onProgress) => engine(config).download(local(), onProgress: onProgress), config.downloadGrace);
      final sent = FakeSpeedSite.mbpsBetween(site.downloadLog, from, to);
      const asked = 2 * (4 << 20) * 8 / 1e6;
      final numbers = 'measured ${result.mbps.toStringAsFixed(1)}, server sent ${sent.toStringAsFixed(1)} '
          '(asked $asked) Mbps';
      expect(result.mbps, inInclusiveRange(sent * 0.75, sent * 1.25), reason: numbers);
      expect(result.mbps, lessThan(asked * 2), reason: 'a late server can catch up, not outrun its rate; $numbers');
    });

    test('upload counts what the line takes, not what it was asked to send', () async {
      // The server reads 24 MB/s per connection, two connections (403 Mbps
      // asked for). Between the engine and the server sit up to ~12 MB per
      // connection: macOS's send and receive buffers (4 MB each at most)
      // and one read the server has taken but not yet counted. At this rate
      // that's small next to what moves in the measured window, and the
      // ramp-up gives the buffers time to fill before it starts.
      site.uploadRate = 24 << 20;
      const config = SpeedTestConfig(
        uploadConnections: 2,
        uploadDuration: Duration(milliseconds: 2000),
        uploadGrace: Duration(milliseconds: 700),
        firstByteTimeout: Duration(seconds: 3),
        requestTimeout: Duration(seconds: 3),
        uploadChunk: 1 << 30,
        streamStagger: Duration.zero,
        tick: Duration(milliseconds: 100),
      );
      final (result, from, to) =
          await measured((onProgress) => engine(config).upload(local(), onProgress: onProgress), config.uploadGrace);
      final received = site.uploaded;
      final taken = FakeSpeedSite.mbpsBetween(site.uploadLog, from, to);
      const asked = 2 * (24 << 20) * 8 / 1e6;
      final numbers = 'measured ${result.mbps.toStringAsFixed(1)}, server took ${taken.toStringAsFixed(1)} '
          '(asked $asked) Mbps; counted ${result.bytes}, received $received bytes';
      expect(result.mbps, inInclusiveRange(taken * 0.7, taken * 1.5), reason: numbers);
      // Counting a body when it's queued rather than sent reads thousands of Mbps.
      expect(result.mbps, lessThan(asked * 2), reason: numbers);
      expect(result.bytes, lessThan(256 << 20), reason: 'a 1 GB request body isn\'t counted before it\'s sent; $numbers');
      expect(result.bytes - received, lessThan(40 << 20), reason: 'only socket buffers in between; $numbers');
    });

    test('a server that refuses the download fails fast with its answer', () async {
      site.noDownload.add('127.0.0.1:${http.port}');
      final watch = Stopwatch()..start();
      await expectLater(engine().download(local()), throwsA(isA<SpeedTestHttpError>()));
      expect(watch.elapsed, lessThan(fast.firstByteTimeout), reason: 'doesn\'t wait out the phase');
    });

    test('stopping ends the phase at once', () async {
      final cancel = SpeedCancelToken();
      final watch = Stopwatch()..start();
      Timer(const Duration(milliseconds: 400), cancel.cancel);
      await expectLater(engine().download(local(), cancel: cancel), throwsA(isA<SpeedTestCancelled>()));
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1100)));
      expect(engine().measureLatency(local(), cancel: cancel), throwsA(isA<SpeedTestCancelled>()));
    });

    test('a server that\'s gone is a DNS failure, not a stream of zeros', () async {
      const gone = SpeedServer(
          kind: SpeedServerKind.ookla, id: 'x', sponsor: 'Gone', city: '', country: '', host: 'speedtest.irnet.invalid:8080', secure: false);
      Object? error;
      try {
        await engine().measureLatency(gone);
      } catch (e) {
        error = e;
      }
      expect(SpeedTestFailure.from(error!, server: gone).title, 'Couldn\'t find the server');
    });
  });

  group('through a CONNECT proxy', () {
    late Directory dir;
    late HttpServer https;
    late ServerSocket proxy;
    late FakeSpeedSite site;
    late SecurityContext trust;
    final connects = <String>[];

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('irnet_speed_tls');
      final result = await Process.run('openssl', [
        'req', '-x509', '-newkey', 'rsa:2048', '-nodes', //
        '-keyout', '${dir.path}/key.pem', '-out', '${dir.path}/cert.pem',
        '-days', '1', '-subj', '/CN=irnet.invalid',
        '-addext', 'subjectAltName=DNS:*.irnet.invalid,DNS:speed.cloudflare.com',
        '-addext', 'basicConstraints=critical,CA:FALSE',
        '-addext', 'keyUsage=critical,digitalSignature,keyEncipherment',
        '-addext', 'extendedKeyUsage=serverAuth',
      ]);
      if (result.exitCode != 0) fail('openssl: ${result.stderr}');
      trust = SecurityContext()..setTrustedCertificates('${dir.path}/cert.pem');
    });
    tearDownAll(() => dir.delete(recursive: true));

    setUp(() async {
      AppSharedPreferences.resetCache();
      SharedPreferences.setMockInitialValues({});
      connects.clear();
      site = FakeSpeedSite();
      final tls = SecurityContext()
        ..useCertificateChain('${dir.path}/cert.pem')
        ..usePrivateKey('${dir.path}/key.pem');
      https = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, tls);
      https.listen(site.handle, onError: (_) {});
      // Resolves nothing itself: every name goes to the fake site, so a
      // request that skipped the proxy would fail to resolve (*.invalid).
      proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      proxy.listen((client) {
        final head = <int>[];
        Socket? upstream;
        late StreamSubscription<List<int>> sub;
        // The engine drops connections at the end of each phase; writes to
        // them fail, which is expected here.
        client.done.catchError((_) {});
        void toClient(List<int> data) {
          try {
            client.add(data);
          } catch (_) {}
        }

        sub = client.listen((data) async {
          if (upstream != null) {
            try {
              upstream!.add(data);
            } catch (_) {}
            return;
          }
          head.addAll(data);
          final text = latin1.decode(head);
          final end = text.indexOf('\r\n\r\n');
          if (end < 0) return;
          sub.pause();
          connects.add(text.substring(0, text.indexOf('\r\n')));
          try {
            upstream = await Socket.connect(InternetAddress.loopbackIPv4, https.port);
          } on SocketException {
            // A busy machine (CI) can reset this, mostly for a connection the
            // engine already gave up on: drop that client, as a proxy would,
            // instead of failing the whole test with an uncaught error.
            client.destroy();
            return;
          }
          upstream!.done.catchError((_) {});
          upstream!.listen(toClient, onDone: client.destroy, onError: (_) => client.destroy());
          toClient(latin1.encode('HTTP/1.1 200 Connection established\r\n\r\n'));
          sub.resume();
        }, onDone: () => upstream?.destroy(), onError: (_) => upstream?.destroy());
      }, onError: (_) {});
      site.list = jsonEncode([
        // Nearest, but slow to answer.
        {
          'url': 'http://slow.irnet.invalid:8080/speedtest/upload.php', 'distance': 1, 'name': 'Tehran',
          'country': 'Iran', 'cc': 'IR', 'sponsor': 'Slow Co', 'id': '1', 'https_functional': 1,
          'host': 'slow.irnet.invalid:8080',
        },
        {
          'url': 'http://fast.irnet.invalid:8080/speedtest/upload.php', 'distance': 5, 'name': 'Tehran',
          'country': 'Iran', 'cc': 'IR', 'sponsor': 'Fast Co', 'id': '2', 'https_functional': 1,
          'host': 'fast.irnet.invalid:8080',
        },
        {
          'url': 'http://broken.irnet.invalid:8080/speedtest/upload.php', 'distance': 6, 'name': 'Karaj',
          'country': 'Iran', 'cc': 'IR', 'sponsor': 'Broken Co', 'id': '3', 'https_functional': 1,
          'host': 'broken.irnet.invalid:8080',
        },
      ]);
      site.slow['slow.irnet.invalid:8080'] = const Duration(milliseconds: 150);
      site.broken.add('broken.irnet.invalid:8080');
    });
    tearDown(() async {
      await proxy.close();
      await https.close(force: true);
    });

    String proxyAddress() => '127.0.0.1:${proxy.port}';

    SpeedTestEngine engine(String? p) =>
        SpeedTestEngine(proxy: p, config: fast, context: trust, listUrl: 'https://list.irnet.invalid/api/js/servers');

    test('ping and jitter go over one tunnel, so they time one round trip', () async {
      final server = SpeedServer.fromOokla({'host': 'fast.irnet.invalid:8080', 'sponsor': 'Fast Co', 'id': '2'})!;
      final stats = await engine(proxyAddress()).measureLatency(server);
      expect(stats.samples, hasLength(fast.pingCount));
      expect(connects, ['CONNECT fast.irnet.invalid:8080 HTTP/1.1']);
      expect(site.requests.where((r) => r.startsWith('HEAD fast.irnet.invalid:8080 /hello')),
          hasLength(fast.pingCount + 1));
    });

    test('a whole test runs through the proxy: lowest-ping server, every phase, history', () async {
      final bloc = SpeedTestBloc(proxy: proxyAddress, via: () => 'VPN Frankfurt · Germany', engine: engine);
      addTearDown(bloc.dispose);
      final events = <String, Map<String, Object>>{};
      Analytics.debugLog = (name, parameters) => events[name] = parameters;
      addTearDown(Analytics.debugReset);
      final phases = <SpeedPhase>[];
      final sub = bloc.state.listen((s) {
        if (phases.isEmpty || phases.last != s.phase) phases.add(s.phase);
      });
      addTearDown(sub.cancel);

      await bloc.start();
      final s = bloc.value;
      expect(s.failure, isNull);
      expect(phases, [
        SpeedPhase.idle,
        SpeedPhase.finding,
        SpeedPhase.ping,
        SpeedPhase.download,
        SpeedPhase.upload,
        SpeedPhase.done,
      ]);
      expect(s.server!.sponsor, 'Fast Co', reason: 'lowest ping, not nearest');
      expect(s.auto, isTrue);
      expect(s.ping, greaterThan(0));
      expect(s.jitter, isNotNull);
      expect(s.download, greaterThan(0));
      expect(s.upload, greaterThan(0));
      expect(s.downloadSeries, isNotEmpty);
      expect(s.bytes, greaterThan(0));
      expect(s.proxy, proxyAddress());

      expect(connects, isNotEmpty);
      expect(connects.every((c) => c.startsWith('CONNECT ') && c.contains('.irnet.invalid')), isTrue,
          reason: 'everything went through the proxy: $connects');
      expect(connects, contains('CONNECT list.irnet.invalid:443 HTTP/1.1'));
      expect(site.requests.where((r) => r.contains('/download')).every((r) => r.contains('fast.irnet.invalid')),
          isTrue);

      final saved = bloc.historyValue.single;
      expect(saved.server.sponsor, 'Fast Co');
      expect(saved.proxied, isTrue);
      expect(saved.via, 'VPN Frankfurt · Germany');
      expect(saved.complete, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('speedTestHistory'), contains('Fast Co'));

      // The picker gets the latencies the test measured.
      final probes = bloc.serversValue.probes;
      expect(probes.first.server.sponsor, 'Fast Co');
      expect(probes.firstWhere((p) => p.server.sponsor == 'Broken Co').ok, isFalse);

      // Analytics (Android only) gets the outcome, not the server or address.
      final event = events['speed_test']!;
      expect(event, containsPair('result', 'done'));
      expect(event, containsPair('server', 'ookla'));
      expect(event, containsPair('auto', 1));
      expect(event, containsPair('proxied', 1));
      expect(event['download_mbps'], greaterThan(0));
      expect(event['upload_mbps'], greaterThan(0));
      expect(event.keys, isNot(contains('failed_at')));
      expect(event.toString(), isNot(contains('Fast Co')));
    });

    test('a server that fails before any data moves is swapped for the next', () async {
      site.noDownload.add('fast.irnet.invalid:8080');
      final bloc = SpeedTestBloc(proxy: proxyAddress, engine: engine);
      addTearDown(bloc.dispose);
      await bloc.start();
      final s = bloc.value;
      expect(s.phase, SpeedPhase.done);
      expect(s.server!.sponsor, 'Slow Co');
      expect(s.notice, contains('Fast Co failed (server error (500))'));
    });

    test('a server the user picked isn\'t swapped, and its failure is explained', () async {
      final bloc = SpeedTestBloc(proxy: proxyAddress, engine: engine);
      addTearDown(bloc.dispose);
      final events = <Map<String, Object>>[];
      Analytics.debugLog = (name, parameters) => events.add({'event': name, ...parameters});
      addTearDown(Analytics.debugReset);
      await bloc.select(SpeedServer.fromOokla({'host': 'broken.irnet.invalid:8080', 'sponsor': 'Broken Co', 'id': '3'}));
      await bloc.start();
      final s = bloc.value;
      expect(s.phase, SpeedPhase.failed);
      expect(s.auto, isFalse);
      expect(s.failure!.title, 'Server error (500)');
      expect(events.single, containsPair('event', 'speed_test'));
      expect(events.single, containsPair('result', 'failed'));
      expect(events.single, containsPair('auto', 0));
      expect(events.single, containsPair('error', 'Server error (500)'));
      expect(events.single, contains('failed_at'));
      expect(s.failure!.message, contains('Broken Co'));
      expect(bloc.historyValue, isEmpty, reason: 'nothing was measured');
      expect((await SharedPreferences.getInstance()).getString('speedTestServer'), contains('Broken Co'));
    });

    test('when speedtest.net\'s list can\'t load, Cloudflare is tested', () async {
      site.listStatus = 503;
      final bloc = SpeedTestBloc(proxy: proxyAddress, engine: engine);
      addTearDown(bloc.dispose);
      await bloc.start();
      final s = bloc.value;
      expect(s.phase, SpeedPhase.done, reason: '${s.failure}');
      expect(s.server!.isCloudflare, isTrue);
      expect(s.server!.place, 'Frankfurt (FRA), Germany');
      expect(s.notice, contains('Couldn\'t load speedtest.net\'s servers'));
      expect(connects, contains('CONNECT speed.cloudflare.com:443 HTTP/1.1'));
    });

    test('a VPN proxy that isn\'t running is named, not blamed on the server', () async {
      final bloc = SpeedTestBloc(proxy: () => '127.0.0.1:1', engine: engine);
      addTearDown(bloc.dispose);
      await bloc.select(SpeedServer.fromOokla({'host': 'fast.irnet.invalid:8080', 'sponsor': 'Fast Co', 'id': '2'}));
      await bloc.start();
      expect(bloc.value.phase, SpeedPhase.failed);
      expect(bloc.value.failure!.title, 'The VPN\'s proxy isn\'t answering');
    });

    test('stopping keeps what was measured and records nothing', () async {
      final bloc = SpeedTestBloc(proxy: proxyAddress, engine: engine);
      addTearDown(bloc.dispose);
      final run = bloc.start();
      await bloc.state.firstWhere((s) => s.phase == SpeedPhase.download && !s.connecting);
      bloc.cancel();
      await run;
      expect(bloc.value.phase, SpeedPhase.cancelled);
      expect(bloc.value.ping, isNotNull);
      expect(bloc.value.download, isNull);
      expect(bloc.historyValue, isEmpty);
    });

    test('history and the chosen server come back after a restart', () async {
      final first = SpeedTestBloc(proxy: proxyAddress, engine: engine, historyLimit: 2);
      await first.select(SpeedServer.fromOokla({'host': 'fast.irnet.invalid:8080', 'sponsor': 'Fast Co', 'id': '2'}));
      for (var i = 0; i < 3; i++) {
        await first.start();
      }
      expect(first.historyValue, hasLength(2), reason: 'capped');
      await first.dispose();

      final second = SpeedTestBloc(proxy: proxyAddress, engine: engine);
      addTearDown(second.dispose);
      await second.initialize();
      expect(second.historyValue, hasLength(2));
      expect(second.selectedValue?.sponsor, 'Fast Co');
      await second.select(null);
      expect((await SharedPreferences.getInstance()).getString('speedTestServer'), isNull);
    });
  });
}
