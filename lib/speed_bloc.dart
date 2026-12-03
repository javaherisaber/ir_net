import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import 'data/shared_preferences.dart';
import 'speedtest/speed_engine.dart';
import 'speedtest/speed_failure.dart';
import 'speedtest/speed_server.dart';
import 'utils/firebase.dart';

enum SpeedPhase { idle, finding, ping, download, upload, done, failed, cancelled }

/// A finished (or partly finished) test, as kept in the history.
class SpeedTestResult {
  const SpeedTestResult({
    required this.at,
    required this.server,
    this.ping,
    this.jitter,
    this.download,
    this.upload,
    this.bytes = 0,
    this.via,
    this.proxied = false,
    this.error,
  });

  final DateTime at;
  final SpeedServer server;
  final double? ping;
  final double? jitter;
  final double? download;
  final double? upload;

  /// Data the test moved, both ways.
  final int bytes;

  /// The connection it measured ("IRNet VPN · Germany", an ISP).
  final String? via;

  /// Went through IRNet's (or the system's) proxy.
  final bool proxied;

  /// What stopped it, when it didn't finish.
  final String? error;

  bool get complete => download != null && upload != null;

  Map<String, dynamic> toJson() => {
        'at': at.millisecondsSinceEpoch,
        'server': server.toJson(),
        if (ping != null) 'ping': ping,
        if (jitter != null) 'jitter': jitter,
        if (download != null) 'download': download,
        if (upload != null) 'upload': upload,
        'bytes': bytes,
        if (via != null) 'via': via,
        if (proxied) 'proxied': true,
        if (error != null) 'error': error,
      };

  static SpeedTestResult? fromJson(Object? json) {
    if (json is! Map) return null;
    final server = SpeedServer.fromJson(json['server']);
    final at = json['at'];
    if (server == null || at is! int) return null;
    double? n(Object? v) => v is num ? v.toDouble() : null;
    return SpeedTestResult(
      at: DateTime.fromMillisecondsSinceEpoch(at),
      server: server,
      ping: n(json['ping']),
      jitter: n(json['jitter']),
      download: n(json['download']),
      upload: n(json['upload']),
      bytes: (json['bytes'] as num?)?.toInt() ?? 0,
      via: json['via'] as String?,
      proxied: json['proxied'] == true,
      error: json['error'] as String?,
    );
  }
}

/// What the Speed test screen shows while (and after) a test runs.
class SpeedTestState {
  const SpeedTestState({
    this.phase = SpeedPhase.idle,
    this.server,
    this.auto = true,
    this.ping,
    this.jitter,
    this.download,
    this.upload,
    this.progress,
    this.live,
    this.connecting = false,
    this.pingSamples = const [],
    this.downloadSeries = const [],
    this.uploadSeries = const [],
    this.status,
    this.failure,
    this.notice,
    this.bytes = 0,
    this.proxy,
  });

  final SpeedPhase phase;

  /// The server being (or last) tested.
  final SpeedServer? server;

  /// Picked as the lowest-ping server rather than by the user.
  final bool auto;
  final double? ping;
  final double? jitter;
  final double? download;
  final double? upload;

  /// Of the current phase, 0…1; null while it can't tell (finding a server).
  final double? progress;

  /// Mbps right now, for the gauge.
  final double? live;

  /// Opening the connections; no data yet.
  final bool connecting;
  final List<double> pingSamples;
  final List<double> downloadSeries;
  final List<double> uploadSeries;

  /// What's happening, in a few words.
  final String? status;
  final SpeedTestFailure? failure;

  /// Something the user should know that didn't stop the test.
  final String? notice;
  final int bytes;

  /// The proxy this test goes through; null when direct.
  final String? proxy;

  bool get running =>
      phase == SpeedPhase.finding ||
      phase == SpeedPhase.ping ||
      phase == SpeedPhase.download ||
      phase == SpeedPhase.upload;

  SpeedTestState copyWith({
    SpeedPhase? phase,
    SpeedServer? server,
    bool? auto,
    double? ping,
    double? jitter,
    double? download,
    double? upload,
    double? Function()? progress,
    double? Function()? live,
    bool? connecting,
    List<double>? pingSamples,
    List<double>? downloadSeries,
    List<double>? uploadSeries,
    String? Function()? status,
    SpeedTestFailure? failure,
    String? Function()? notice,
    int? bytes,
  }) =>
      SpeedTestState(
        phase: phase ?? this.phase,
        server: server ?? this.server,
        auto: auto ?? this.auto,
        ping: ping ?? this.ping,
        jitter: jitter ?? this.jitter,
        download: download ?? this.download,
        upload: upload ?? this.upload,
        progress: progress == null ? this.progress : progress(),
        live: live == null ? this.live : live(),
        connecting: connecting ?? this.connecting,
        pingSamples: pingSamples ?? this.pingSamples,
        downloadSeries: downloadSeries ?? this.downloadSeries,
        uploadSeries: uploadSeries ?? this.uploadSeries,
        status: status == null ? this.status : status(),
        failure: failure ?? this.failure,
        notice: notice == null ? this.notice : notice(),
        bytes: bytes ?? this.bytes,
        proxy: proxy,
      );
}

/// The latest ping on its own, without a speed test: what the Home tile
/// shows, refreshed with IRNet's other checks.
class QuickPing {
  const QuickPing({this.ms, this.server, this.at, this.checking = false, this.error});

  /// The lowest round trip, in ms.
  final double? ms;

  /// Where it went: the user's speed test server, else Cloudflare's nearest
  /// edge, or the server of the speed test that measured it.
  final SpeedServer? server;
  final DateTime? at;

  /// A check is running; [ms] is still the previous one.
  final bool checking;

  /// Why the last check got no answer.
  final String? error;
}

/// The server picker's list: servers near the exit with their latency.
class SpeedServerList {
  const SpeedServerList(
      {this.loading = false, this.probing = false, this.probes = const [], this.query = '', this.failure});

  /// Fetching the list.
  final bool loading;

  /// Timing the servers.
  final bool probing;

  /// Lowest latency first once timed; in distance order before that.
  final List<ServerProbe> probes;
  final String query;
  final SpeedTestFailure? failure;
}

class _Failed implements Exception {
  const _Failed(this.failure);
  final SpeedTestFailure failure;
}

/// Runs speed tests, keeps their history and the chosen server.
class SpeedTestBloc {
  /// [proxy]: the HTTP proxy IRNet's requests use (the VPN's, or a system
  /// proxy), read when a test starts. [via]: names the connection being
  /// measured, for the history.
  SpeedTestBloc({
    required String? Function() proxy,
    String? Function()? via,
    SpeedTestEngine Function(String? proxy)? engine,
    this.historyLimit = 20,
  })  : _proxy = proxy,
        _via = via,
        _engine = engine ?? ((p) => SpeedTestEngine(proxy: p));

  final String? Function() _proxy;
  final String? Function()? _via;
  final SpeedTestEngine Function(String? proxy) _engine;
  final int historyLimit;

  /// How many automatic picks a test tries before giving up on them.
  static const autoCandidates = 3;

  final _state = BehaviorSubject<SpeedTestState>.seeded(const SpeedTestState());
  final _history = BehaviorSubject<List<SpeedTestResult>>.seeded(const []);
  final _selected = BehaviorSubject<SpeedServer?>.seeded(null);
  final _servers = BehaviorSubject<SpeedServerList>.seeded(const SpeedServerList());
  final _quickPing = BehaviorSubject<QuickPing>.seeded(const QuickPing());

  Stream<SpeedTestState> get state => _state.stream;
  SpeedTestState get value => _state.value;
  Stream<List<SpeedTestResult>> get history => _history.stream;
  List<SpeedTestResult> get historyValue => _history.value;

  /// The user's server; null picks the lowest-ping one each time.
  Stream<SpeedServer?> get selected => _selected.stream;
  SpeedServer? get selectedValue => _selected.value;
  Stream<SpeedServerList> get servers => _servers.stream;
  SpeedServerList get serversValue => _servers.value;

  /// The latest ping, from [checkPing] or the last speed test.
  Stream<QuickPing> get quickPing => _quickPing.stream;
  QuickPing get quickPingValue => _quickPing.value;

  /// Round trips a [checkPing] takes; the lowest is the ping.
  static const quickPingCount = 5;

  /// The proxy a test started now would go through; null when direct.
  String? get proxy => _proxy();

  SpeedCancelToken? _run;
  SpeedCancelToken? _listLoad;
  SpeedCancelToken? _pingRun;
  bool _loaded = false;

  /// Loads the history and the chosen server.
  Future<void> initialize() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final saved = await AppSharedPreferences.speedTestHistory;
      if (saved != null) {
        final list = jsonDecode(saved);
        if (list is List) {
          _history.value = list.map(SpeedTestResult.fromJson).whereType<SpeedTestResult>().toList();
        }
      }
      final server = await AppSharedPreferences.speedTestServer;
      if (server != null) _selected.value = SpeedServer.fromJson(jsonDecode(server));
    } catch (e) {
      debugPrint('Speed test history unreadable: $e');
    }
  }

  // ─────────────────────────── servers ───────────────────────────

  /// Uses [server] from now on; null goes back to the lowest-ping one.
  Future<void> select(SpeedServer? server) async {
    _selected.value = server;
    try {
      await AppSharedPreferences.setSpeedTestServer(server == null ? null : jsonEncode(server.toJson()));
    } catch (e) {
      debugPrint('Speed test server not saved: $e');
    }
  }

  /// Fetches servers near the exit (or matching [search]) and times them.
  Future<void> loadServers({String? search}) async {
    _listLoad?.cancel();
    final token = _listLoad = SpeedCancelToken();
    final query = search?.trim() ?? '';
    final engine = _engine(_proxy());
    _servers.value = SpeedServerList(loading: true, query: query, probes: _servers.value.probes);
    try {
      final list = await engine.fetchServers(search: query, limit: query.isEmpty ? 10 : 20, cancel: token);
      if (query.isEmpty) unawaited(_cacheList(list));
      final all = [...list, if (query.isEmpty || 'cloudflare'.contains(query.toLowerCase())) SpeedServer.cloudflare];
      _servers.value = SpeedServerList(probing: true, query: query, probes: [for (final s in all) ServerProbe(s)]);
      final probes = await engine.probeAll(all, cancel: token);
      if (!token.isCancelled) _servers.value = SpeedServerList(query: query, probes: probes);
    } on SpeedTestCancelled {
      return;
    } catch (e) {
      if (token.isCancelled) return;
      final cached = query.isEmpty ? await _cachedList() : const <SpeedServer>[];
      _servers.value = SpeedServerList(
        query: query,
        failure: SpeedTestFailure.from(e),
        probes: [
          for (final s in [...cached, SpeedServer.cloudflare]) ServerProbe(s)
        ],
      );
    }
  }

  void stopLoadingServers() => _listLoad?.cancel();

  Future<void> _cacheList(List<SpeedServer> list) async {
    if (list.isEmpty) return;
    try {
      await AppSharedPreferences.setSpeedTestServerList(jsonEncode([for (final s in list) s.toJson()]));
    } catch (_) {}
  }

  Future<List<SpeedServer>> _cachedList() async {
    try {
      final saved = await AppSharedPreferences.speedTestServerList;
      if (saved == null) return const [];
      final list = jsonDecode(saved);
      return list is List ? list.map(SpeedServer.fromJson).whereType<SpeedServer>().toList() : const [];
    } catch (_) {
      return const [];
    }
  }

  // ─────────────────────────── quick ping ───────────────────────────

  /// Measures ping on its own, through the same proxy as a test: to the
  /// user's speed test server, else to Cloudflare's nearest edge (always
  /// there, and nearest to wherever the traffic comes out). A new check
  /// replaces one still running (the route may have changed); none runs
  /// during a test, which measures its own.
  Future<void> checkPing() async {
    if (value.running || _quickPing.isClosed) return;
    _pingRun?.cancel();
    final token = _pingRun = SpeedCancelToken();
    final previous = _quickPing.value;
    _quickPing.value = QuickPing(ms: previous.ms, server: previous.server, at: previous.at, checking: true);
    final proxy = _proxy();
    final engine = _engine(proxy);
    var server = _selected.value ?? SpeedServer.cloudflare;
    try {
      if (server.isCloudflare && server.city == SpeedServer.cloudflare.city) {
        final named = await engine.probe(server, samples: 0, cancel: token);
        if (named.error != null) throw named.error!;
        server = named.server;
      }
      final latency = await engine.measureLatency(server, count: quickPingCount, cancel: token);
      if (identical(_pingRun, token)) {
        _quickPing.value = QuickPing(ms: latency.ping, server: server, at: DateTime.now());
      }
    } on SpeedTestCancelled {
      return;
    } catch (e) {
      if (token.isCancelled || !identical(_pingRun, token)) return;
      final failure = SpeedTestFailure.from(e, server: server, proxy: proxy, phase: 'ping');
      _quickPing.value = QuickPing(server: server, at: DateTime.now(), error: failure.title);
    } finally {
      if (identical(_pingRun, token)) _pingRun = null;
    }
  }

  // ─────────────────────────── test ───────────────────────────

  void _emit(SpeedTestState s) {
    if (!_state.isClosed) _state.value = s;
  }

  /// Stops the running test; what it measured so far stays on screen.
  void cancel() => _run?.cancel();

  /// Runs a test: finds a server (unless one is chosen), then measures ping
  /// and jitter, download and upload.
  Future<void> start() async {
    if (value.running) return;
    // The test measures ping itself; a check alongside it would skew both.
    _pingRun?.cancel();
    if (_quickPing.value.checking) {
      final q = _quickPing.value;
      _quickPing.value = QuickPing(ms: q.ms, server: q.server, at: q.at, error: q.error);
    }
    final token = _run = SpeedCancelToken();
    final proxy = _proxy();
    final engine = _engine(proxy);
    final chosen = _selected.value;
    final auto = chosen == null;
    var s = SpeedTestState(
      phase: SpeedPhase.finding,
      server: chosen,
      auto: auto,
      proxy: proxy,
      status: auto ? 'Loading servers from speedtest.net' : 'Connecting to ${chosen.sponsor}',
    );
    _emit(s);
    String? notice;
    SpeedServer? server = chosen;
    var phase = 'ping';
    try {
      final candidates = auto ? await _candidates(engine, token, (n) => notice = n) : [chosen];
      if (notice != null) _emit(s = s.copyWith(notice: () => notice));

      // Ping and download, moving on to the next automatic pick when a
      // server fails before any data has moved.
      for (var i = 0;; i++) {
        server = candidates[i];
        try {
          if (server.isCloudflare && server.city == SpeedServer.cloudflare.city) {
            final named = await engine.probe(server, samples: 0, cancel: token);
            if (named.error != null) throw named.error!;
            server = named.server;
          }
          phase = 'ping';
          _emit(s = s.copyWith(
            phase: SpeedPhase.ping,
            server: server,
            progress: () => 0,
            status: () => 'Measuring ping',
            pingSamples: const [],
          ));
          final samples = <double>[];
          final latency = await engine.measureLatency(server, cancel: token, onSample: (ms, index) {
            samples.add(ms);
            _emit(s = s.copyWith(
              pingSamples: List.unmodifiable(samples),
              progress: () => (index + 1) / engine.config.pingCount,
            ));
          });
          _emit(s = s.copyWith(ping: latency.ping, jitter: latency.jitter, pingSamples: latency.samples));
          // The freshest ping there is, for the Home tile too.
          _quickPing.value = QuickPing(ms: latency.ping, server: server, at: DateTime.now());

          phase = 'download';
          _emit(s = s.copyWith(
              phase: SpeedPhase.download,
              progress: () => 0,
              live: () => null,
              connecting: true,
              status: () => 'Connecting'));
          final series = <double>[];
          final download = await engine.download(server, cancel: token, onProgress: (p) {
            if (p.current != null) series.add(p.current!);
            _emit(s = s.copyWith(
              progress: () => p.progress,
              live: () => p.current,
              connecting: p.connecting,
              downloadSeries: List.unmodifiable(series),
              bytes: p.bytes,
              status: () =>
                  p.connecting ? 'Connecting' : 'Downloading over ${engine.config.downloadConnections} connections',
            ));
          });
          _emit(s = s.copyWith(download: download.mbps, bytes: download.bytes, live: () => null));
          break;
        } on SpeedTestCancelled {
          rethrow;
        } catch (e) {
          final failure = SpeedTestFailure.from(e, server: server, proxy: proxy, phase: phase);
          if (!auto || i + 1 >= candidates.length) throw _Failed(failure);
          final next = candidates[i + 1];
          notice = '${server!.sponsor} failed (${failure.title.toLowerCase()}), so ${next.sponsor} was tested instead.';
          _emit(s = SpeedTestState(
            phase: SpeedPhase.ping,
            server: next,
            auto: true,
            proxy: proxy,
            notice: notice,
            status: 'Switching to ${next.sponsor}',
          ));
        }
      }

      phase = 'upload';
      final downloaded = s.bytes;
      _emit(s = s.copyWith(
          phase: SpeedPhase.upload, progress: () => 0, live: () => null, connecting: true, status: () => 'Connecting'));
      final series = <double>[];
      final upload = await engine.upload(server, cancel: token, onProgress: (p) {
        if (p.current != null) series.add(p.current!);
        _emit(s = s.copyWith(
          progress: () => p.progress,
          live: () => p.current,
          connecting: p.connecting,
          uploadSeries: List.unmodifiable(series),
          bytes: downloaded + p.bytes,
          status: () => p.connecting ? 'Connecting' : 'Uploading over ${engine.config.uploadConnections} connections',
        ));
      });
      _emit(s = s.copyWith(
        phase: SpeedPhase.done,
        upload: upload.mbps,
        bytes: downloaded + upload.bytes,
        progress: () => 1,
        live: () => null,
        connecting: false,
        status: () => null,
      ));
      _log(s, 'done');
      await _record(s);
    } on SpeedTestCancelled {
      _emit(s.copyWith(phase: SpeedPhase.cancelled, live: () => null, connecting: false, status: () => null));
      _log(s, 'cancelled');
    } catch (e) {
      final failure = e is _Failed ? e.failure : SpeedTestFailure.from(e, server: server, proxy: proxy, phase: phase);
      _emit(s = s.copyWith(
        phase: SpeedPhase.failed,
        failure: failure,
        live: () => null,
        connecting: false,
        status: () => null,
      ));
      _log(s, 'failed', failedAt: phase);
      if (s.ping != null) await _record(s);
    } finally {
      if (identical(_run, token)) _run = null;
    }
  }

  /// Analytics (Android only): the outcome and what was measured, never the
  /// server or an address. [failedAt]: the phase that failed.
  static void _log(SpeedTestState s, String result, {String? failedAt}) {
    double tenth(double v) => (v * 10).round() / 10;
    Analytics.event('speed_test', {
      'result': result,
      if (s.server != null) 'server': s.server!.kind.name,
      'auto': s.auto ? 1 : 0,
      'proxied': s.proxy != null ? 1 : 0,
      if (s.ping != null) 'ping_ms': s.ping!.round(),
      if (s.download != null) 'download_mbps': tenth(s.download!),
      if (s.upload != null) 'upload_mbps': tenth(s.upload!),
      if (failedAt != null) 'failed_at': failedAt,
      if (s.failure != null) 'error': s.failure!.title,
    });
  }

  /// Servers to try, best first: speedtest.net's nearest by latency, with
  /// Cloudflare as the last resort.
  Future<List<SpeedServer>> _candidates(
      SpeedTestEngine engine, SpeedCancelToken token, void Function(String) notice) async {
    List<SpeedServer> list;
    try {
      list = await engine.fetchServers(cancel: token);
      unawaited(_cacheList(list));
    } on SpeedTestCancelled {
      rethrow;
    } catch (e) {
      final failure = SpeedTestFailure.from(e);
      list = await _cachedList();
      notice(list.isEmpty
          ? 'Couldn\'t load speedtest.net\'s servers (${failure.title.toLowerCase()}), so Cloudflare is tested.'
          : 'Couldn\'t load speedtest.net\'s servers (${failure.title.toLowerCase()}); using the last list.');
    }
    token.check();
    if (list.isEmpty) return [SpeedServer.cloudflare];
    _emit(value.copyWith(status: () => 'Finding the lowest-ping server of ${list.length}'));
    final probes = await engine.probeAll(list, cancel: token);
    // The picker shows these latencies too.
    _servers.value = SpeedServerList(probes: [...probes, const ServerProbe(SpeedServer.cloudflare)]);
    final answering = [
      for (final p in probes)
        if (p.ok) p.server
    ];
    if (answering.isEmpty) {
      notice('None of the ${list.length} nearest speedtest.net servers answered, so Cloudflare is tested.');
    }
    return [...answering.take(autoCandidates), SpeedServer.cloudflare];
  }

  Future<void> _record(SpeedTestState s) async {
    final server = s.server;
    if (server == null) return;
    final result = SpeedTestResult(
      at: DateTime.now(),
      server: server,
      ping: s.ping,
      jitter: s.jitter,
      download: s.download,
      upload: s.upload,
      bytes: s.bytes,
      via: _via?.call(),
      proxied: s.proxy != null,
      error: s.failure?.title,
    );
    final list = [result, ..._history.value];
    _history.value = list.length > historyLimit ? list.sublist(0, historyLimit) : list;
    try {
      await AppSharedPreferences.setSpeedTestHistory(jsonEncode([for (final r in _history.value) r.toJson()]));
    } catch (e) {
      debugPrint('Speed test history not saved: $e');
    }
  }

  Future<void> clearHistory() async {
    _history.value = const [];
    try {
      await AppSharedPreferences.setSpeedTestHistory('[]');
    } catch (_) {}
  }

  Future<void> dispose() async {
    _run?.cancel();
    _listLoad?.cancel();
    _pingRun?.cancel();
    await Future.wait([_state.close(), _history.close(), _selected.close(), _servers.close(), _quickPing.close()]);
  }
}
