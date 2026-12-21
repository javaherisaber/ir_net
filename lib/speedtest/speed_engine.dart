/// Measures ping, jitter, download and upload against a [SpeedServer], the
/// way speedtest.net's web test does: pick the server with the lowest
/// latency from a nearby list, time a series of small requests on a warm
/// connection, then move data over several connections at once for a fixed
/// time and leave the ramp-up out of the result.
///
/// Every request follows [SpeedTestEngine.proxy]: on Android IRNet is
/// outside its own VPN, so without it the test would measure the bare line.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../utils/proxy_tunnel.dart';
import 'speed_math.dart';
import 'speed_server.dart';

class SpeedTestConfig {
  const SpeedTestConfig({
    this.pingCount = 10,
    this.downloadConnections = 6,
    this.uploadConnections = 4,
    this.downloadDuration = const Duration(seconds: 10),
    this.uploadDuration = const Duration(seconds: 10),
    this.downloadGrace = const Duration(milliseconds: 1500),
    this.uploadGrace = const Duration(milliseconds: 2500),
    this.firstByteTimeout = const Duration(seconds: 12),
    this.connectTimeout = const Duration(seconds: 8),
    this.requestTimeout = const Duration(seconds: 8),
    this.probeTimeout = const Duration(seconds: 6),
    this.downloadChunk = 50000000,
    this.uploadChunk = 25000000,
    this.streamStagger = const Duration(milliseconds: 150),
    this.tick = const Duration(milliseconds: 200),
  });

  /// Timed requests in the latency phase (after one warm-up).
  final int pingCount;
  final int downloadConnections;
  final int uploadConnections;

  /// How long data moves once it starts flowing.
  final Duration downloadDuration;
  final Duration uploadDuration;

  /// Ramp-up left out of the result.
  final Duration downloadGrace;
  final Duration uploadGrace;

  /// A phase that moved no data by then fails.
  final Duration firstByteTimeout;
  final Duration connectTimeout;
  final Duration requestTimeout;

  /// Per server while choosing the nearest.
  final Duration probeTimeout;

  /// Bytes per request; a connection asks again when one finishes. Big, as
  /// each new request through a proxy opens a new tunnel; Cloudflare refuses
  /// 100 MB.
  final int downloadChunk;
  final int uploadChunk;

  /// Gap between opening each connection.
  final Duration streamStagger;

  /// How often progress is reported.
  final Duration tick;
}

/// Lets the user stop a test; closes whatever is open right away.
class SpeedCancelToken {
  bool _cancelled = false;
  final _hooks = <void Function()>{};

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final hook in _hooks.toList()) {
      hook();
    }
    _hooks.clear();
  }

  /// Runs [hook] on cancel; returns a function that unregisters it.
  void Function() onCancel(void Function() hook) {
    if (_cancelled) {
      hook();
      return () {};
    }
    _hooks.add(hook);
    return () => _hooks.remove(hook);
  }

  void check() {
    if (_cancelled) throw const SpeedTestCancelled();
  }
}

class SpeedTestCancelled implements Exception {
  const SpeedTestCancelled();
  @override
  String toString() => 'Speed test stopped';
}

/// The server answered, but not with a success.
class SpeedTestHttpError implements Exception {
  const SpeedTestHttpError(this.status, this.reason);
  final int status;
  final String reason;
  @override
  String toString() => 'HTTP $status${reason.isEmpty ? '' : ' $reason'}';
}

/// The answer isn't what a speed test server sends.
class SpeedTestBadAnswer implements Exception {
  const SpeedTestBadAnswer(this.detail);
  final String detail;
  @override
  String toString() => detail;
}

/// A phase ran out of time without moving any data.
class SpeedTestNoData implements Exception {
  const SpeedTestNoData(this.phase, this.waited);
  final String phase;
  final Duration waited;
  @override
  String toString() => 'No $phase data within ${waited.inSeconds} s';
}

/// A server's latency while choosing one, or why it didn't answer.
class ServerProbe {
  const ServerProbe(this.server, {this.latency, this.error});
  final SpeedServer server;
  final double? latency;
  final Object? error;
  bool get ok => latency != null;
}

class ThroughputProgress {
  const ThroughputProgress({
    required this.progress,
    required this.bytes,
    this.current,
    this.result,
    this.connecting = false,
  });

  /// Of the phase's time, 0…1.
  final double progress;
  final int bytes;

  /// Mbps over the last moment, for the gauge.
  final double? current;

  /// The phase's result so far, Mbps.
  final double? result;

  /// Waiting for the first data.
  final bool connecting;
}

class ThroughputResult {
  const ThroughputResult({required this.mbps, required this.bytes, required this.series});
  final double mbps;
  final int bytes;

  /// Speed at each tick (Mbps), for the chart.
  final List<double> series;
}

class SpeedTestEngine {
  SpeedTestEngine({
    this.proxy,
    this.config = const SpeedTestConfig(),
    this.listUrl = defaultListUrl,
    this.secureServers = true,
    this.context,
  });

  /// "host:port" (or "user:pass@host:port"); null connects directly.
  final String? proxy;
  final SpeedTestConfig config;

  /// TLS trust (tests' self-signed servers); null uses the system's.
  final SecurityContext? context;

  /// speedtest.net's server list. It is ordered by distance from the IP that
  /// asks, so fetched through the VPN it lists servers near the VPN's exit.
  final String listUrl;

  /// Servers from the list are tested over HTTPS; tests use plain HTTP.
  final bool secureServers;

  static const defaultListUrl = 'https://www.speedtest.net/api/js/servers';

  final _random = math.Random();
  late final Uint8List _payload = _randomBytes(1 << 20);

  HttpClient newClient() {
    final client = HttpClient(context: context)
      ..connectionTimeout = config.connectTimeout
      ..idleTimeout = const Duration(seconds: 15)
      ..autoUncompress = false
      ..userAgent = 'IRNet speed test';
    final p = proxy;
    client.findProxy = p == null ? (_) => 'DIRECT' : (_) => 'PROXY $p';
    return client;
  }

  // ─────────────────────────── servers ───────────────────────────

  /// Up to [limit] servers near where the traffic comes out, nearest first;
  /// [search] matches city, country or sponsor instead.
  Future<List<SpeedServer>> fetchServers({String? search, int limit = 10, SpeedCancelToken? cancel}) async {
    final query = search?.trim() ?? '';
    final uri = Uri.parse(listUrl).replace(queryParameters: {
      'engine': 'js',
      'https_functional': 'true',
      'limit': '$limit',
      if (query.isNotEmpty) 'search': query,
    });
    final client = newClient();
    final unhook = cancel?.onCancel(() => client.close(force: true));
    try {
      final body = await _get(client, uri, timeout: const Duration(seconds: 12), maxBytes: 1 << 20);
      cancel?.check();
      final Object? json;
      try {
        json = jsonDecode(body);
      } on FormatException {
        throw const SpeedTestBadAnswer('speedtest.net sent something other than a server list');
      }
      final servers = SpeedServer.listFromOokla(json);
      return secureServers ? servers : [for (final s in servers) _plain(s)];
    } catch (e) {
      if (cancel?.isCancelled == true) throw const SpeedTestCancelled();
      rethrow;
    } finally {
      unhook?.call();
      client.close(force: true);
    }
  }

  /// Checks [server] answers like a speed test server and times it.
  /// Cloudflare's comes back named after the edge that answered.
  Future<ServerProbe> probe(SpeedServer server, {int samples = 2, SpeedCancelToken? cancel}) async {
    _PingLine? line;
    var named = server;
    var closed = false;
    final unhook = cancel?.onCancel(() {
      closed = true;
      line?.close();
    });
    try {
      Future<ServerProbe> run() async {
        if (server.isCloudflare) named = await _cloudflareEdge(server);
        line = _openPingLine(server, config.probeTimeout);
        if (closed) line!.close();
        // Sets up DNS, TCP, TLS and the proxy's tunnel; checks the answer.
        await line!.warmUp();
        double? best;
        for (var i = 0; i < samples; i++) {
          final ms = await line!.ping();
          best = best == null ? ms : math.min(best, ms);
        }
        return ServerProbe(named, latency: best);
      }

      return await run().timeout(config.probeTimeout * (samples + 2));
    } catch (e) {
      if (cancel?.isCancelled == true) throw const SpeedTestCancelled();
      return ServerProbe(named, error: e);
    } finally {
      unhook?.call();
      line?.close();
    }
  }

  /// Which Cloudflare edge answers ("colo=FRA" in its trace).
  Future<SpeedServer> _cloudflareEdge(SpeedServer server) async {
    final client = newClient();
    try {
      final trace = await _get(client, server.base.replace(path: '/cdn-cgi/trace'), timeout: config.probeTimeout);
      final colo = RegExp(r'^colo=(\w+)$', multiLine: true).firstMatch(trace)?.group(1);
      return colo == null ? server : server.withEdge(colo);
    } finally {
      client.close(force: true);
    }
  }

  /// Probes [servers] at once; answering ones first, lowest latency first.
  Future<List<ServerProbe>> probeAll(List<SpeedServer> servers, {SpeedCancelToken? cancel}) async {
    final probes = await Future.wait([for (final s in servers) probe(s, cancel: cancel)]);
    cancel?.check();
    return sortProbes(probes);
  }

  static List<ServerProbe> sortProbes(List<ServerProbe> probes) {
    final sorted = [...probes];
    sorted.sort((a, b) {
      if (a.ok != b.ok) return a.ok ? -1 : 1;
      if (!a.ok) return 0;
      return a.latency!.compareTo(b.latency!);
    });
    return sorted;
  }

  // ─────────────────────────── latency ───────────────────────────

  /// Ping and jitter from [count] (default [SpeedTestConfig.pingCount])
  /// requests on one warm connection; [onSample] gets each round trip (ms)
  /// as it comes.
  Future<LatencyStats> measureLatency(
    SpeedServer server, {
    void Function(double ms, int index)? onSample,
    SpeedCancelToken? cancel,
    int? count,
  }) async {
    final line = _openPingLine(server, config.requestTimeout);
    final unhook = cancel?.onCancel(line.close);
    try {
      await line.warmUp();
      final samples = <double>[];
      var lost = 0;
      Object? lastError;
      for (var i = 0; i < (count ?? config.pingCount); i++) {
        cancel?.check();
        try {
          final ms = await line.ping();
          samples.add(ms);
          onSample?.call(ms, i);
        } catch (e) {
          cancel?.check();
          lost++;
          lastError = e;
        }
      }
      final stats = LatencyStats.of(samples, lost: lost);
      if (stats == null) throw lastError ?? const SpeedTestNoData('ping', Duration.zero);
      return stats;
    } catch (e) {
      if (cancel?.isCancelled == true) throw const SpeedTestCancelled();
      rethrow;
    } finally {
      unhook?.call();
      line.close();
    }
  }

  /// HTTPS through a proxy gets its own kept-open tunnel: HttpClient opens a
  /// new one per request there, and every sample would time the setup.
  _PingLine _openPingLine(SpeedServer server, Duration timeout) {
    final p = proxy;
    if (p != null && server.secure) return _TunnelPingLine(this, p, server, timeout);
    return _ClientPingLine(this, server, timeout);
  }

  // ─────────────────────────── throughput ───────────────────────────

  Future<ThroughputResult> download(
    SpeedServer server, {
    void Function(ThroughputProgress)? onProgress,
    SpeedCancelToken? cancel,
  }) {
    return _throughput(
      phase: 'download',
      connections: config.downloadConnections,
      duration: config.downloadDuration,
      grace: config.downloadGrace,
      onProgress: onProgress,
      cancel: cancel,
      request: (client, count, running) async {
        final req = await client.getUrl(server.downloadUri(config.downloadChunk, _nonce()));
        _fresh(req);
        final res = await req.close().timeout(config.requestTimeout);
        if (res.statusCode != HttpStatus.ok) {
          unawaited(res.drain<void>().catchError((_) {}));
          throw SpeedTestHttpError(res.statusCode, res.reasonPhrase);
        }
        await for (final data in res) {
          count(data.length);
          if (!running()) break;
        }
      },
    );
  }

  Future<ThroughputResult> upload(
    SpeedServer server, {
    void Function(ThroughputProgress)? onProgress,
    SpeedCancelToken? cancel,
  }) {
    return _throughput(
      phase: 'upload',
      connections: config.uploadConnections,
      duration: config.uploadDuration,
      grace: config.uploadGrace,
      onProgress: onProgress,
      cancel: cancel,
      request: (client, count, running) async {
        final size = config.uploadChunk;
        final req = await client.postUrl(server.uploadUri(_nonce()));
        _fresh(req);
        req.headers.contentType = ContentType.binary;
        req.contentLength = size;
        // The socket pulls the body as it sends, so counting what it takes
        // follows the line's pace (the ramp-up hides the buffers filling).
        await req.addStream(_body(size, count, running));
        if (!running()) {
          req.abort();
          return;
        }
        final res = await req.close().timeout(config.requestTimeout);
        await res.drain<void>();
        if (res.statusCode != HttpStatus.ok) throw SpeedTestHttpError(res.statusCode, res.reasonPhrase);
      },
    );
  }

  Stream<List<int>> _body(int size, void Function(int) count, bool Function() running) async* {
    const slice = 64 * 1024;
    var sent = 0;
    while (sent < size && running()) {
      final n = math.min(slice, size - sent);
      final offset = _random.nextInt(_payload.length - n);
      yield Uint8List.sublistView(_payload, offset, offset + n);
      count(n);
      sent += n;
    }
  }

  Future<ThroughputResult> _throughput({
    required String phase,
    required int connections,
    required Duration duration,
    required Duration grace,
    required Future<void> Function(HttpClient client, void Function(int) count, bool Function() running) request,
    void Function(ThroughputProgress)? onProgress,
    SpeedCancelToken? cancel,
  }) async {
    cancel?.check();
    final client = newClient();
    final meter = ThroughputMeter(grace: grace);
    final watch = Stopwatch()..start();
    final series = <double>[];
    final done = Completer<void>();
    var running = true;
    Object? firstError;
    var gaveUp = 0;

    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final unhook = cancel?.onCancel(finish);
    void count(int bytes) {
      if (running) meter.add(bytes, watch.elapsed);
    }

    bool isRunning() => running;

    Future<void> connection(int index) async {
      await Future<void>.delayed(config.streamStagger * index);
      var failures = 0;
      while (running) {
        try {
          await request(client, count, isRunning);
          failures = 0;
        } catch (e) {
          if (!running) return;
          firstError ??= e;
          failures++;
          // A server that refuses outright won't change its mind; a dropped
          // connection is opened again, like speedtest.net does.
          final refused = e is SpeedTestHttpError && meter.totalBytes == 0;
          if (refused || failures >= 3) {
            if (++gaveUp == connections) finish();
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
    }

    final workers = [for (var i = 0; i < connections; i++) connection(i)];

    void report() {
      final now = watch.elapsed;
      meter.mark(now);
      final first = meter.firstByteAt;
      final elapsed = first == null ? Duration.zero : now - first;
      if (first == null ? now >= config.firstByteTimeout : elapsed >= duration) finish();
      final current = meter.current(now);
      if (current != null) series.add(current);
      onProgress?.call(ThroughputProgress(
        progress: first == null ? 0 : (elapsed.inMicroseconds / duration.inMicroseconds).clamp(0.0, 1.0),
        bytes: meter.totalBytes,
        current: current,
        result: meter.graceOver ? meter.result(now) : current,
        connecting: first == null,
      ));
    }

    final ticker = Timer.periodic(config.tick, (_) => report());
    try {
      await done.future;
    } finally {
      running = false;
      ticker.cancel();
      unhook?.call();
    }
    final end = watch.elapsed;
    client.close(force: true);
    // Closing the client ends the open requests; their errors don't matter now.
    await Future.wait(workers).timeout(const Duration(seconds: 2), onTimeout: () => const []);
    if (cancel?.isCancelled == true) throw const SpeedTestCancelled();
    final result = meter.result(end);
    if (result == null) throw firstError ?? SpeedTestNoData(phase, config.firstByteTimeout);
    return ThroughputResult(mbps: result, bytes: meter.totalBytes, series: List.unmodifiable(series));
  }

  // ─────────────────────────── helpers ───────────────────────────

  /// GETs [uri] on [client] (reusing its warm connection) and returns the
  /// body as text; non-200 answers throw [SpeedTestHttpError].
  Future<String> _get(HttpClient client, Uri uri, {required Duration timeout, int maxBytes = 64 * 1024}) async {
    Future<String> run() async {
      final req = await client.getUrl(uri);
      _fresh(req);
      final res = await req.close();
      final bytes = BytesBuilder(copy: false);
      await for (final data in res) {
        if (bytes.length < maxBytes) bytes.add(data);
      }
      if (res.statusCode != HttpStatus.ok) throw SpeedTestHttpError(res.statusCode, res.reasonPhrase);
      return utf8.decode(bytes.takeBytes(), allowMalformed: true);
    }

    return run().timeout(timeout);
  }

  static void _fresh(HttpClientRequest req) {
    req.followRedirects = false;
    req.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity');
  }

  String _nonce() => '${DateTime.now().microsecondsSinceEpoch}${_random.nextInt(1 << 30)}';

  Uint8List _randomBytes(int length) {
    final bytes = Uint8List(length);
    for (var i = 0; i < length; i++) {
      bytes[i] = _random.nextInt(256);
    }
    return bytes;
  }

  static String _clip(String s) {
    final line = s.trim().split('\n').first;
    return line.length > 40 ? '${line.substring(0, 40)}…' : line;
  }

  static SpeedServer _plain(SpeedServer s) => SpeedServer(
        kind: s.kind,
        id: s.id,
        sponsor: s.sponsor,
        city: s.city,
        country: s.country,
        countryCode: s.countryCode,
        host: s.host,
        lat: s.lat,
        lon: s.lon,
        distanceKm: s.distanceKm,
        secure: false,
        label: s.label,
      );
}

/// Times small requests to a server over one connection kept open.
abstract class _PingLine {
  /// The first request: sets the connection up, and checks the server
  /// answers like a speed test server.
  Future<void> warmUp();

  /// One round trip on the warm connection, in ms.
  Future<double> ping();

  void close();
}

/// Direct, or plain HTTP through a proxy: HttpClient keeps these alive.
class _ClientPingLine implements _PingLine {
  _ClientPingLine(this.engine, this.server, this.timeout) : client = engine.newClient();

  final SpeedTestEngine engine;
  final SpeedServer server;
  final Duration timeout;
  final HttpClient client;

  @override
  Future<void> warmUp() async {
    final body = await engine._get(client, server.pingUri(engine._nonce()), timeout: timeout);
    if (!server.isCloudflare && !body.toLowerCase().startsWith('hello')) {
      throw SpeedTestBadAnswer('Not a speed test server (answered "${SpeedTestEngine._clip(body)}")');
    }
  }

  @override
  Future<double> ping() async {
    // HttpClient hands the last request's connection back to its pool a
    // moment after the body ends. Asked again at once, it would open a new
    // connection, and this sample would time its TCP and TLS setup.
    await Future<void>.delayed(Duration.zero);
    final watch = Stopwatch()..start();
    await engine._get(client, server.pingUri(engine._nonce()), timeout: timeout);
    return watch.elapsedMicroseconds / 1000;
  }

  @override
  void close() => client.close(force: true);
}

/// HTTPS through the proxy, over a CONNECT tunnel of its own.
class _TunnelPingLine implements _PingLine {
  _TunnelPingLine(this.engine, this.proxy, this.server, this.timeout);

  final SpeedTestEngine engine;
  final String proxy;
  final SpeedServer server;
  final Duration timeout;
  ProxyHttpsConnection? _connection;
  bool _closed = false;

  String _path() {
    final uri = server.pingUri(engine._nonce());
    return uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
  }

  Future<int> _head(ProxyHttpsConnection connection) => connection.head(_path(), timeout: timeout);

  @override
  Future<void> warmUp() async {
    _connection?.close();
    final uri = server.base;
    final connection =
        await ProxyHttpsConnection.open(proxy, uri.host, uri.port, timeout: timeout, context: engine.context);
    if (_closed) {
      connection.close();
      throw const SpeedTestCancelled();
    }
    _connection = connection;
    final status = await _head(connection);
    if (status != HttpStatus.ok) throw SpeedTestHttpError(status, '');
  }

  @override
  Future<double> ping() async {
    // The server may have closed it while idle: set up a new one first.
    if (_connection?.isOpen != true) await warmUp();
    final watch = Stopwatch()..start();
    final status = await _head(_connection!);
    if (status != HttpStatus.ok) throw SpeedTestHttpError(status, '');
    return watch.elapsedMicroseconds / 1000;
  }

  @override
  void close() {
    _closed = true;
    _connection?.close();
  }
}
