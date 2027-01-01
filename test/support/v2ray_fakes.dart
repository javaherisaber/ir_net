import 'dart:async';
import 'dart:io';

import 'package:ir_net/v2ray/kill_switch.dart';
import 'package:ir_net/v2ray/models.dart';
import 'package:ir_net/v2ray/routing_rules.dart';
import 'package:ir_net/v2ray/vpn_engine.dart';
import 'package:ir_net/v2ray/xray_runner.dart';

/// Records connects instead of starting a core or touching the OS proxy.
class FakeEngine implements VpnEngine {
  /// What [reconnectHelps] says, and how often it was asked.
  bool helps = false;
  int helpsAsked = 0;

  @override
  Future<bool> reconnectHelps() async {
    helpsAsked++;
    return helps;
  }

  FakeEngine(this.assetDir);
  final Directory assetDir;
  final events$ = StreamController<EngineEvent>.broadcast();
  final connects = <FakeConnect>[];
  VpnMode defaultModeValue = VpnMode.proxy;
  int disconnects = 0;
  int cancels = 0;
  Object? failWith;

  /// Holds [connect] back until it completes, as a hotspot to join or a
  /// change to go through would. [cancelConnect] ends the wait of the one
  /// in progress (it fails), and lets go of the hold.
  Completer<void>? hold;
  Completer<void>? _held;

  /// Every [connect] call, failed ones included.
  int attempts = 0;

  /// Where the share entry ends up (EngineSession.sharePort).
  int? sharePort;

  /// What [probe] answers; a function so tests can count calls, or hold an
  /// answer back (a stopped core answers nothing until a timeout).
  FutureOr<bool> Function() probeResult = () => true;
  int probes = 0;

  @override
  String? activeOutboundTag;

  @override
  String? testInterface;

  @override
  Future<String?> currentTestInterface() async => testInterface;

  @override
  String? get unsupportedReason => null;

  @override
  VpnMode get defaultMode => defaultModeValue;

  @override
  XrayRunner? get testRunner => null;

  @override
  Future<Directory?> assetDirectory() async => assetDir;

  @override
  Stream<EngineEvent> get events => events$.stream;

  @override
  Future<EngineSession> connect(List<V2rayProfile> profiles, ConnectOptions options) async {
    attempts++;
    final waiting = hold;
    if (waiting != null) {
      final held = _held = Completer<void>();
      unawaited(waiting.future.then((_) {
        if (!held.isCompleted) held.complete();
      }));
      try {
        await held.future;
      } finally {
        if (identical(_held, held)) _held = null;
      }
    }
    if (failWith != null) throw failWith!;
    connects.add(FakeConnect(profiles, options));
    return EngineSession(
        httpProxy: options.mode == VpnMode.tunnel ? null : '127.0.0.1:10809', sharePort: sharePort, systemProxy: true);
  }

  /// What [prepare] does: a password prompt, say.
  Future<void> Function(VpnMode mode)? onPrepare;

  @override
  Future<void> prepare(VpnMode mode) async => onPrepare?.call(mode);

  @override
  Future<bool> probe() async {
    probes++;
    return probeResult();
  }

  @override
  void cancelConnect() {
    cancels++;
    final waiting = _held;
    if (waiting != null && !waiting.isCompleted) {
      hold = null;
      waiting.completeError(const VpnCancelled());
    }
  }

  @override
  Future<void> disconnect() async => disconnects++;

  @override
  Future<void> recover() async {}

  @override
  Future<void> lookUpAhead(List<V2rayProfile> profiles) async {}
}

class FakeConnect {
  FakeConnect(this.profiles, this.options);
  final List<V2rayProfile> profiles;
  final ConnectOptions options;

  String get id => profiles.first.id;
  List<String> get ids => profiles.map((p) => p.id).toList();
  bool get bypassLan => options.bypassLan;
  CompiledRules get rules => options.rules;
  VpnMode get mode => options.mode;
}

/// Records cuts and restores instead of touching the network.
class FakeKillSwitch extends KillSwitch {
  final log = <String>[];
  Object? failWith;

  @override
  Future<Map<String, dynamic>> cut() async {
    if (failWith != null) throw failWith!;
    log.add('cut');
    return {'adapters': ['Wi-Fi', 'Ethernet']};
  }

  @override
  Future<void> restore(Map<String, dynamic> state) async {
    if (failWith != null) throw failWith!;
    log.add('restore ${(state['adapters'] as List?)?.join(',')}');
  }
}
