import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:ir_net/data/call_quality.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/utils/call_monitor.dart';
import 'package:ir_net/utils/call_tester.dart';

import 'charts.dart';
import 'components.dart';
import 'format.dart';
import 'quality_widgets.dart';
import 'theme.dart';

String formatMos(double? mos) => mos == null ? '--' : mos.toStringAsFixed(1);

/// Voice / video call quality: continuous estimates from the background
/// probes plus an on-demand simulated call.
class CallQualityCard extends StatelessWidget {
  const CallQualityCard({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QualityLive>(
      stream: bloc.quality.live,
      builder: (context, liveSnap) {
        final live = liveSnap.data;
        if (live == null || !live.supported) return const SizedBox.shrink();
        return StreamBuilder<CallTestState>(
          stream: bloc.quality.callTest,
          builder: (context, stateSnap) {
            final state = stateSnap.data ?? const CallTestState(CallTestStatus.idle);
            return StreamBuilder<List<CallTestEntry>>(
              stream: bloc.quality.callTests,
              builder: (context, testsSnap) {
                final tests = testsSnap.data ?? const <CallTestEntry>[];
                return StreamBuilder<CallMonitorState>(
                  stream: bloc.quality.callMonitor.state,
                  builder: (context, monitorSnap) =>
                      _card(live, state, tests, monitoring: monitorSnap.data?.active ?? false),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _card(QualityLive live, CallTestState state, List<CallTestEntry> tests, {required bool monitoring}) {
    final server = live.server?.ip;
    CallTestEntry? latestHere;
    for (final t in tests) {
      if (t.result.server == server) {
        latestHere = t;
        break;
      }
    }
    // No estimate until there are enough probes for a verdict.
    final voice = live.recent.callVerdict(CallKind.voice);
    final video = live.recent.callVerdict(CallKind.video);
    final measuring = live.measuring ? live.recent.evidence : null;
    final tier = latestHere?.result.tier;
    final videoNote = tier == null
        ? 'Run a call test to check bandwidth for video'
        : '${tier.label} · ${formatMbps(latestHere!.result.downMbps)} ↓ / ${formatMbps(latestHere.result.upMbps)} ↑';
    final viaTcp = voice?.viaTcp ?? false;
    final source = live.udpSkipped
        // Nothing was sent over UDP, so nothing is known to be blocked.
        ? 'UDP isn\'t measured behind a proxy: estimated from HTTPS'
        : viaTcp
            ? 'UDP blocked: call apps fall back to slower TCP relays'
            : 'Last ${QualityLive.liveWindow.inMinutes} min of probes';

    return AppCard(
      padding: EdgeInsets.all(compact ? 16 : 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.phone_in_talk_outlined, size: 16, color: AppColors.accent),
              const SizedBox(width: 9),
              Expanded(
                child: Text('ONLINE CALLS',
                    style: AppText.ui(12, FontWeight.w600, AppColors.text2, letterSpacing: 0.6)),
              ),
              Tooltip(
                message: monitoring ? 'Stop the call monitor first: the test would disturb it' : '',
                child: AppButton(
                  label: state.running ? 'Testing ${(state.progress!.fraction * 100).round()}%' : 'Test a call',
                  icon: state.running ? null : Icons.play_arrow,
                  kind: AppButtonKind.ghostAccent,
                  height: 34,
                  onPressed: state.running || monitoring ? null : bloc.quality.runCallTest,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          LayoutBuilder(builder: (context, c) {
            final tiles = [
              _CallTile(kind: CallKind.voice, quality: voice, note: source, measuring: measuring),
              _CallTile(kind: CallKind.video, quality: video, note: videoNote, measuring: measuring),
            ];
            if (c.maxWidth < 520) {
              return Column(children: [tiles[0], const SizedBox(height: 10), tiles[1]]);
            }
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: tiles[0]),
                  const SizedBox(width: 10),
                  Expanded(child: tiles[1]),
                ],
              ),
            );
          }),
          if (state.running) ...[
            const SizedBox(height: 14),
            _Progress(state.progress!),
          ],
          if (state.status == CallTestStatus.failed) ...[
            const SizedBox(height: 14),
            InfoBanner(state.error ?? 'The call test failed', icon: Icons.error_outline),
          ],
          if (tests.isNotEmpty) ...[
            const SizedBox(height: 16),
            Container(height: 1, color: AppColors.line),
            const SizedBox(height: 12),
            _RecentTests(tests.take(5).toList()),
          ],
          const SizedBox(height: 12),
          Text(
            'MOS from the ITU-T G.107 E-model (1–4.5; 4.0 and up is a good call). A call test sends '
            '400 voice-sized packets over 8 seconds, like a real call, then checks bandwidth for '
            'video (about 4 MB of data).',
            style: AppText.ui(10.5, FontWeight.w400, AppColors.text3, height: 1.45),
          ),
        ],
      ),
    );
  }
}

String formatMbps(double? mbps) {
  if (mbps == null) return '?';
  return mbps < 10 ? '${mbps.toStringAsFixed(1)} Mbps' : '${mbps.round()} Mbps';
}

class _CallTile extends StatelessWidget {
  const _CallTile({required this.kind, required this.quality, required this.note, this.measuring});

  final CallKind kind;
  final CallQuality? quality;
  final String note;

  /// The evidence so far (0–1) while the connection is still being measured.
  final double? measuring;

  @override
  Widget build(BuildContext context) {
    final q = quality;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: BoxDecoration(
        color: const Color(0x08FFFFFF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(kind == CallKind.voice ? Icons.call_outlined : Icons.videocam_outlined,
                  size: 14, color: AppColors.text3),
              const SizedBox(width: 7),
              Expanded(child: Overline(kind.label)),
              _MosGrade(q, measuring: measuring),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(formatMos(q?.mos), style: AppText.ui(30, FontWeight.w700, q == null ? AppColors.text3 : AppColors.text, height: 1)),
              const SizedBox(width: 6),
              Text('MOS', style: AppText.ui(12, FontWeight.w500, AppColors.text3)),
            ],
          ),
          const SizedBox(height: 10),
          MosMeter(q?.mos),
          const SizedBox(height: 8),
          Text(note, style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.35)),
        ],
      ),
    );
  }
}

class _MosGrade extends StatelessWidget {
  const _MosGrade(this.quality, {this.measuring});
  final CallQuality? quality;
  final double? measuring;

  @override
  Widget build(BuildContext context) {
    final evidence = measuring;
    if (evidence != null) {
      return Pill(
        label: measuringLabel,
        leading: EvidenceRing(evidence),
        textColor: AppColors.accent,
        background: AppColors.accentSoft,
      );
    }
    final grade = quality?.grade;
    return Pill(
      label: grade?.label ?? 'No data',
      dotColor: gradeColor(grade),
      textColor: grade == null ? AppColors.text3 : gradeColor(grade),
      background: grade == null ? AppColors.card2 : gradeColor(grade).withValues(alpha: 0.12),
    );
  }
}

/// MOS on a 1–4.5 track; the fill wears the grade's status colour.
class MosMeter extends StatelessWidget {
  const MosMeter(this.mos, {super.key});
  final double? mos;

  @override
  Widget build(BuildContext context) {
    final value = mos;
    final fraction = value == null ? 0.0 : ((value - 1) / 3.5).clamp(0.0, 1.0);
    final color = value == null ? AppColors.text3 : gradeColor(CallQuality.gradeOfMos(value));
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: Container(
        height: 6,
        color: AppColors.grid,
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: fraction,
          child: Container(decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
        ),
      ),
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress(this.progress);
  final CallTestProgress progress;

  @override
  Widget build(BuildContext context) {
    final text = switch (progress.phase) {
      CallTestPhase.voice => 'Simulating an 8-second voice call (50 packets a second)…',
      CallTestPhase.download => 'Checking download bandwidth for video…',
      CallTestPhase.upload => 'Checking upload bandwidth for video…',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TrackBar(fraction: progress.fraction),
        const SizedBox(height: 8),
        Text(text, style: AppText.ui(11.5, FontWeight.w500, AppColors.text2)),
      ],
    );
  }
}

class _RecentTests extends StatelessWidget {
  const _RecentTests(this.tests);
  final List<CallTestEntry> tests;

  @override
  Widget build(BuildContext context) {
    final latest = tests.first.result;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('LAST CALL TEST', style: AppText.overline(AppColors.text3)),
        const SizedBox(height: 6),
        Text(
          '${latest.sent} packets · ${formatPercent(latest.lossPercent)} lost · '
          '${latest.late} too late · longest dropout ${latest.maxBurst * 20} ms · '
          'jitter ${formatMs(latest.jitter)} · ping ${formatMs(latest.rttMedian)} (p95 ${formatMs(latest.rttP95)})',
          style: AppText.mono(11, FontWeight.w500, AppColors.text2, height: 1.5),
        ),
        if (latest.udpBlocked)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('No UDP replies: this connection blocks UDP, so call apps fall back to TCP relays.',
                style: AppText.ui(11, FontWeight.w500, AppColors.warn)),
          ),
        const SizedBox(height: 10),
        for (final t in tests) _TestRow(t),
      ],
    );
  }
}

class _TestRow extends StatelessWidget {
  const _TestRow(this.entry);
  final CallTestEntry entry;

  @override
  Widget build(BuildContext context) {
    final r = entry.result;
    final info = entry.server;
    final title = info == null ? (r.server.isEmpty ? 'Unknown network' : r.server) : serverTitle(info);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          FlagIcon(info?.countryCode, width: 18),
          const SizedBox(width: 9),
          Expanded(
            child: Text('$title · ${formatDayClock(r.at.millisecondsSinceEpoch / 1000)}',
                overflow: TextOverflow.ellipsis,
                style: AppText.ui(11.5, FontWeight.w500, AppColors.text2)),
          ),
          _mini(Icons.call_outlined, r.voice.mos),
          const SizedBox(width: 12),
          _mini(Icons.videocam_outlined, r.video.mos),
          const SizedBox(width: 12),
          SizedBox(
            width: 92,
            child: Text(r.tier?.label ?? 'bandwidth ?',
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
                style: AppText.ui(11, FontWeight.w500, AppColors.text3)),
          ),
        ],
      ),
    );
  }

  Widget _mini(IconData icon, double mos) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: AppColors.text3),
          const SizedBox(width: 4),
          StatusDot(gradeColor(CallQuality.gradeOfMos(mos)), size: 5),
          const SizedBox(width: 4),
          Text(formatMos(mos), style: AppText.mono(11.5, FontWeight.w600, AppColors.text)),
        ],
      );
}

// ───────────────────────────── during a call ─────────────────────────────

/// The call monitor: the connection second by second while a real call runs
/// in another app, with the MOS the call gets over the last 30 seconds.
class CallMonitorCard extends StatelessWidget {
  const CallMonitorCard({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final monitor = bloc.quality.callMonitor;
    return StreamBuilder<CallMonitorState>(
      stream: monitor.state,
      initialData: monitor.value,
      builder: (context, snapshot) => _card(snapshot.data ?? const CallMonitorState(), monitor),
    );
  }

  Widget _card(CallMonitorState state, CallMonitor monitor) {
    final status = state.status;
    final running = status == CallMonitorStatus.running;
    final hasData = running || (status == CallMonitorStatus.stopped && state.session != null);
    return AppCard(
      padding: EdgeInsets.all(compact ? 16 : 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.monitor_heart_outlined, size: 16, color: AppColors.accent),
              const SizedBox(width: 9),
              Expanded(
                child: Text('DURING A CALL',
                    style: AppText.ui(12, FontWeight.w600, AppColors.text2, letterSpacing: 0.6)),
              ),
              if (running) ...[
                Pill(
                  label: _clock(state.elapsed),
                  dotColor: AppColors.bad,
                  textColor: AppColors.text,
                  background: AppColors.badSoft,
                ),
                const SizedBox(width: 8),
              ],
              AppButton(
                label: switch (status) {
                  CallMonitorStatus.starting => 'Starting…',
                  CallMonitorStatus.running => 'Stop',
                  _ => compact ? 'Start' : 'Start monitoring',
                },
                icon: state.active ? Icons.stop_rounded : Icons.play_arrow,
                kind: state.active ? AppButtonKind.danger : AppButtonKind.ghostAccent,
                height: 34,
                onPressed: switch (status) {
                  CallMonitorStatus.starting => null,
                  CallMonitorStatus.running => monitor.stop,
                  _ => monitor.start,
                },
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (status == CallMonitorStatus.failed) ...[
            InfoBanner(state.error ?? 'The call monitor couldn\'t start', icon: Icons.error_outline),
            const SizedBox(height: 12),
          ],
          if (hasData) ..._results(state) else _intro(),
          const SizedBox(height: 12),
          Text(
            'Every 100 ms IRNet sends a voice-sized packet to a STUN server (about 13 kbps each way) and times '
            'the reply: the delay, jitter and loss the call\'s audio meets, though the call\'s own server may '
            'sit elsewhere. MOS is over the last 30 seconds; a dropout is 300 ms or more of lost or late packets.'
            '${_iOS ? ' iOS pauses IRNet in the background, so keep it on screen or monitor from another '
                'device on the same network.' : ''}',
            style: AppText.ui(10.5, FontWeight.w400, AppColors.text3, height: 1.45),
          ),
        ],
      ),
    );
  }

  static bool get _iOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  Widget _intro() => Text(
        'Start this before or during a call in Zoom, Google Meet, Teams, WhatsApp or Telegram, and see what '
        'the connection does while you talk: delay spikes, jitter and lost packets, second by second.',
        style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.45),
      );

  List<Widget> _results(CallMonitorState state) {
    final recent = state.recent;
    final session = state.session;
    final warmup = state.status == CallMonitorStatus.running && state.elapsed < const Duration(seconds: 5)
        ? state.elapsed.inMilliseconds / 5000
        : null;
    final worst = state.worstVoiceMos;
    final stopped = state.status == CallMonitorStatus.stopped;
    final shown = stopped ? session : recent;
    final note = stopped
        ? 'Whole call · ${formatDuration(state.elapsed)}'
        : worst == null
            ? 'Last 30 s'
            : 'Last 30 s · worst so far ${formatMos(worst)}';
    return [
      if (state.udpBlocked) ...[
        const InfoBanner(
          'No replies: this connection blocks UDP, so call apps fall back to slower TCP relays.',
          icon: Icons.block,
        ),
        const SizedBox(height: 12),
      ],
      LayoutBuilder(builder: (context, c) {
        final tiles = [
          _CallTile(kind: CallKind.voice, quality: shown?.voice, note: note, measuring: warmup),
          _CallTile(kind: CallKind.video, quality: shown?.video, note: note, measuring: warmup),
        ];
        if (c.maxWidth < 520) return Column(children: [tiles[0], const SizedBox(height: 10), tiles[1]]);
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [Expanded(child: tiles[0]), const SizedBox(width: 10), Expanded(child: tiles[1])],
          ),
        );
      }),
      const SizedBox(height: 12),
      Wrap(
        spacing: 22,
        runSpacing: 10,
        children: [
          _Stat('Delay', formatMs(shown?.rttMedian), hint: shown?.rttP95 == null ? null : 'p95 ${formatMs(shown!.rttP95)}'),
          _Stat('Jitter', formatMs(shown?.jitter)),
          _Stat('Lost', formatPercent(shown?.lossPercent),
              hint: (shown?.late ?? 0) > 0 ? '${formatPercent(shown!.latePercent)} late' : null),
          _Stat('Dropouts', '${state.dropoutCount}',
              hint: state.dropoutCount == 0 ? null : 'longest ${state.longestDropout.inMilliseconds} ms'),
          if (state.sent > 0) _Stat('Packets', '${state.received} / ${state.sent}'),
        ],
      ),
      if (state.seconds.isNotEmpty) ...[
        const SizedBox(height: 16),
        CallMonitorChart(state: state, height: compact ? 100 : 120),
      ],
      if (state.dropouts.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('LATEST DROPOUTS', style: AppText.overline(AppColors.text3)),
        const SizedBox(height: 6),
        for (final d in state.dropouts.take(4))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              '${formatClock(d.at.millisecondsSinceEpoch / 1000, seconds: true)} · '
              '${d.length.inMilliseconds} ms with no audio',
              style: AppText.mono(11, FontWeight.w500, AppColors.text2),
            ),
          ),
      ],
      if (stopped) ...[
        const SizedBox(height: 10),
        Text(
          'Stopped. The numbers above cover the whole ${formatDuration(state.elapsed)}; start again for a new call.',
          style: AppText.ui(11.5, FontWeight.w500, AppColors.text2),
        ),
      ],
    ];
  }

  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return m >= 60
        ? '${d.inHours}:${(m % 60).toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        : '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value, {this.hint});
  final String label;
  final String value;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Overline(label),
        const SizedBox(height: 3),
        Text(value, style: AppText.mono(14, FontWeight.w600, AppColors.text)),
        if (hint != null) Text(hint!, style: AppText.ui(10.5, FontWeight.w400, AppColors.text3)),
      ],
    );
  }
}

/// The monitor's last two minutes: each second's delay (its fastest–slowest
/// range as a band) and jitter, and the packets the call missed.
class CallMonitorChart extends StatelessWidget {
  const CallMonitorChart({super.key, required this.state, this.height = 120});
  final CallMonitorState state;
  final double height;

  @override
  Widget build(BuildContext context) {
    double t(CallSecond s) => s.at.millisecondsSinceEpoch / 1000;
    final seconds = state.seconds;
    final to = t(seconds.last) + 1;
    final from = to - 120;
    final bySecond = {for (final s in seconds) t(s): s};
    return TimeChart(
      from: from,
      to: to,
      step: 1,
      panels: [
        ChartPanel(
          title: 'Delay and jitter · last 2 minutes',
          height: height,
          minYMax: 100,
          yFormat: (v) => '${v.round()}',
          showLegend: true,
          series: [
            ChartSeries(
              label: 'Delay',
              color: AppColors.series1,
              band: true,
              points: [for (final s in seconds) ChartPoint(t(s), s.rttMs, lo: s.minRttMs, hi: s.maxRttMs)],
            ),
            ChartSeries(
              label: 'Jitter',
              color: AppColors.series2,
              points: [for (final s in seconds) ChartPoint(t(s), s.jitterMs)],
            ),
          ],
        ),
        ChartPanel(
          title: 'Lost or late',
          height: 46,
          minYMax: 10,
          yFormat: (v) => '${v.round()}%',
          series: [
            ChartSeries(
              label: 'Lost or late',
              color: AppColors.bad,
              style: SeriesStyle.columns,
              points: [for (final s in seconds) ChartPoint(t(s), s.missedPercent)],
            ),
          ],
        ),
      ],
      tooltipTitle: (x) => formatClock(x, seconds: true),
      tooltipLines: (x) {
        final s = bySecond[x];
        if (s == null) return const [];
        return [
          TooltipLine('Delay', s.rttMs == null ? 'no replies' : '${formatMs(s.rttMs)} (${formatMs(s.minRttMs)}–${formatMs(s.maxRttMs)})',
              color: AppColors.series1),
          TooltipLine('Jitter', formatMs(s.jitterMs), color: AppColors.series2),
          TooltipLine('Lost / late', '${s.sent - s.received} / ${s.late} of ${s.sent}',
              color: AppColors.bad, key: TooltipKey.box),
        ];
      },
    );
  }
}

/// Home's way to Call quality on phones.
class CallSummaryCard extends StatelessWidget {
  const CallSummaryCard({super.key, this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<CallMonitorState>(
      stream: bloc.quality.callMonitor.state,
      initialData: bloc.quality.callMonitor.value,
      builder: (context, snapshot) {
        final monitor = snapshot.data;
        final running = monitor?.status == CallMonitorStatus.running;
        final mos = monitor?.recent?.voice.mos;
        return AppCard(
          onTap: onTap,
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
          child: Row(
            children: [
              const IconTile(icon: Icons.headset_mic_outlined, size: 36, iconSize: 18, radius: 11),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Call quality', style: AppText.ui(13.5, FontWeight.w600, AppColors.text)),
                    const SizedBox(height: 2),
                    Text(
                      running
                          ? 'Monitoring a call${mos == null ? '' : ' · voice ${formatMos(mos)} MOS'}'
                          : 'Microphone, speaker, camera and calls',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.ui(11.5, FontWeight.w400, running ? AppColors.accent : AppColors.text3),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, size: 20, color: AppColors.text3),
            ],
          ),
        );
      },
    );
  }
}
