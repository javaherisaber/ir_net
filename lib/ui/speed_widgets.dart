import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/speed_bloc.dart';
import 'package:ir_net/speedtest/speed_engine.dart';
import 'package:ir_net/speedtest/speed_failure.dart';
import 'package:ir_net/speedtest/speed_math.dart';
import 'package:ir_net/speedtest/speed_server.dart';

import 'components.dart';
import 'format.dart';
import 'theme.dart';

const _downColor = AppColors.series1;
const _upColor = AppColors.series2;

/// The value to show for a metric: the live one while its phase runs.
double? _downloadOf(SpeedTestState s) => s.download ?? (s.phase == SpeedPhase.download ? s.live : null);
double? _uploadOf(SpeedTestState s) => s.upload ?? (s.phase == SpeedPhase.upload ? s.live : null);

String _ago(DateTime at) {
  final d = DateTime.now().difference(at);
  if (d.inSeconds < 45) return 'just now';
  return '${formatDuration(d)} ago';
}

/// The VPN's local proxy carries a password ("irnet:secret@127.0.0.1:10809"):
/// never put it on screen, where screenshots get shared.
String _routeText(String? proxy) =>
    proxy == null ? 'Direct connection' : 'Through proxy ${proxy.substring(proxy.lastIndexOf('@') + 1)}';

Color _latencyColor(double ms) => ms < 60 ? AppColors.good : (ms < 180 ? AppColors.warn : AppColors.bad);

Widget _serverMark(SpeedServer? server, {double size = 40}) {
  if (server == null) {
    return IconTile(icon: Icons.bolt, size: size, iconSize: size * 0.5, radius: size * 0.3);
  }
  if (server.isCloudflare && server.countryCode == null) {
    return IconTile(icon: Icons.cloud_outlined, size: size, iconSize: size * 0.5, radius: size * 0.3);
  }
  return CountryFlagTile(
    countryCode: server.countryCode,
    size: size,
    width: size * 1.3,
    iconSize: size * 0.5,
    radius: size * 0.25,
  );
}

/// Start / Stop, bound to the running test.
class SpeedRunButton extends StatelessWidget {
  const SpeedRunButton({super.key, this.expand = true, this.height = 52, this.compact = false});
  final bool expand;
  final double height;

  /// Shorter labels, for the Home tile.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SpeedTestState>(
      stream: bloc.speed.state,
      initialData: bloc.speed.value,
      builder: (context, snapshot) {
        final s = snapshot.data!;
        if (s.running) {
          return AppButton(
            label: 'Stop',
            icon: Icons.stop_rounded,
            kind: AppButtonKind.danger,
            height: height,
            expand: expand,
            onPressed: bloc.speed.cancel,
          );
        }
        final again = s.phase != SpeedPhase.idle;
        return AppButton(
          label: compact ? (again ? 'Run again' : 'Run test') : (again ? 'Test again' : 'Start test'),
          icon: again ? Icons.refresh : Icons.play_arrow,
          kind: compact ? AppButtonKind.ghostAccent : AppButtonKind.primary,
          height: height,
          expand: expand,
          onPressed: bloc.speed.start,
        );
      },
    );
  }
}

/// The Speed test screen (mobile page and desktop section).
class SpeedTestView extends StatelessWidget {
  const SpeedTestView({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SpeedTestState>(
      stream: bloc.speed.state,
      initialData: bloc.speed.value,
      builder: (context, snapshot) {
        final s = snapshot.data!;
        return LayoutBuilder(builder: (context, c) {
          final wide = c.maxWidth >= 820;
          final banners = [
            if (s.failure != null) ...[_FailureBanner(s.failure!), const SizedBox(height: 14)],
            if (s.notice != null) ...[_NoticeBanner(s.notice!), const SizedBox(height: 14)],
          ];
          if (!wide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SpeedServerCard(state: s, compact: true),
                const SizedBox(height: 12),
                ...banners,
                SpeedGaugeCard(state: s, compact: c.maxWidth < 420),
                const SizedBox(height: 12),
                SpeedMetrics(state: s, columns: c.maxWidth < 560 ? 2 : 4),
                const SizedBox(height: 18),
                const SpeedHistoryCard(compact: true),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ...banners,
                    SpeedGaugeCard(state: s),
                    const SizedBox(height: 14),
                    SpeedMetrics(state: s, columns: 4),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                flex: 5,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SpeedServerCard(state: s),
                    const SizedBox(height: 14),
                    const SpeedHistoryCard(),
                  ],
                ),
              ),
            ],
          );
        });
      },
    );
  }
}

// ───────────────────────────── server ─────────────────────────────

/// The server the test runs against, how it was picked, the route, and
/// the way to change it.
class SpeedServerCard extends StatelessWidget {
  const SpeedServerCard({super.key, required this.state, this.compact = false});
  final SpeedTestState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SpeedServer?>(
      stream: bloc.speed.selected,
      initialData: bloc.speed.selectedValue,
      builder: (context, snapshot) {
        final chosen = snapshot.data;
        final s = state;
        // While (and after) a test: the server it used. Before: the choice.
        final shown = s.phase == SpeedPhase.idle ? chosen : (s.server ?? chosen);
        final auto = s.phase == SpeedPhase.idle ? chosen == null : s.auto;
        final proxy = s.phase == SpeedPhase.idle ? bloc.speed.proxy : s.proxy;
        final last = bloc.speed.historyValue.firstOrNull;

        final String title;
        final String subtitle;
        String? host;
        if (shown == null) {
          title = s.phase == SpeedPhase.finding ? 'Finding a server…' : 'Automatic';
          subtitle = s.phase == SpeedPhase.finding
              ? (s.status ?? 'Loading servers from speedtest.net')
              : 'The lowest-ping speedtest.net server near you'
                  '${last != null ? ' · last: ${last.server.sponsor}' : ''}';
        } else {
          title = shown.sponsor;
          final distance = shown.distanceKm;
          subtitle = [
            if (shown.place.isNotEmpty) shown.place,
            if (distance != null) '$distance km',
          ].join(' · ');
          host = shown.displayHost;
        }

        return AppCard(
          padding: EdgeInsets.all(compact ? 14 : 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Overline('Server'),
                  const Spacer(),
                  AppButton(
                    label: 'Change',
                    icon: Icons.tune,
                    kind: AppButtonKind.outline,
                    height: 32,
                    onPressed: s.running ? null : () => showSpeedServerPicker(context),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  _serverMark(shown, size: compact ? 36 : 40),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.ui(15, FontWeight.w600, AppColors.text)),
                        const SizedBox(height: 2),
                        Text(subtitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.ui(12, FontWeight.w400, AppColors.text2)),
                        if (host != null) ...[
                          const SizedBox(height: 3),
                          Text(host,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppText.mono(11, FontWeight.w500, AppColors.text3)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  Pill(
                    label: auto ? 'Lowest ping' : 'Chosen by you',
                    leading: Icon(auto ? Icons.bolt : Icons.push_pin_outlined, size: 13, color: AppColors.text2),
                    borderColor: AppColors.line2,
                  ),
                  Pill(
                    label: _routeText(proxy),
                    shrink: true,
                    leading: Icon(proxy == null ? Icons.lan_outlined : Icons.vpn_lock_outlined,
                        size: 13, color: proxy == null ? AppColors.text2 : AppColors.accent),
                    textColor: proxy == null ? AppColors.text2 : AppColors.accent,
                    borderColor: proxy == null ? AppColors.line2 : const Color(0x4D33D6C6),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

Future<void> showSpeedServerPicker(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const SpeedServerPicker());

/// Servers near the exit with their ping, a search, and "Automatic".
class SpeedServerPicker extends StatefulWidget {
  const SpeedServerPicker({super.key});

  @override
  State<SpeedServerPicker> createState() => _SpeedServerPickerState();
}

class _SpeedServerPickerState extends State<SpeedServerPicker> {
  final _search = TextEditingController();
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    if (!bloc.speed.value.running) bloc.speed.loadServers();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    bloc.speed.stopLoadingServers();
    super.dispose();
  }

  void _query(String text) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), () => bloc.speed.loadServers(search: text));
  }

  Future<void> _pick(SpeedServer? server) async {
    await bloc.speed.select(server);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: AppColors.card,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16), side: const BorderSide(color: AppColors.line2)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 640),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Speed test server', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
              const SizedBox(height: 4),
              Text('speedtest.net\'s servers near where your traffic comes out, with their ping from here.',
                  style: AppText.ui(12, FontWeight.w400, AppColors.text3, height: 1.4)),
              const SizedBox(height: 12),
              TextField(
                controller: _search,
                onChanged: _query,
                onSubmitted: (v) {
                  _debounce?.cancel();
                  bloc.speed.loadServers(search: v);
                },
                textInputAction: TextInputAction.search,
                style: AppText.ui(13, FontWeight.w500, AppColors.text),
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search, size: 18, color: AppColors.text3),
                  hintText: 'Search city, country or provider',
                  hintStyle: AppText.ui(13, FontWeight.w400, AppColors.text3),
                  filled: true,
                  fillColor: AppColors.bg,
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: AppColors.line2)),
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: StreamBuilder<SpeedServer?>(
                  stream: bloc.speed.selected,
                  initialData: bloc.speed.selectedValue,
                  builder: (context, selected) {
                    return StreamBuilder<SpeedServerList>(
                      stream: bloc.speed.servers,
                      initialData: bloc.speed.serversValue,
                      builder: (context, snapshot) {
                        final list = snapshot.data!;
                        final chosen = selected.data;
                        final rows = <Widget>[
                          if (list.query.isEmpty)
                            _PickerRow(
                              leading: _serverMark(null, size: 34),
                              title: 'Automatic',
                              subtitle: 'Lowest-ping server, picked at each test',
                              selected: chosen == null,
                              onTap: () => _pick(null),
                            ),
                          for (final p in list.probes)
                            _PickerRow(
                              leading: _serverMark(p.server, size: 34),
                              title: p.server.sponsor,
                              subtitle: [
                                if (p.server.place.isNotEmpty) p.server.place,
                                if (p.server.distanceKm != null) '${p.server.distanceKm} km',
                              ].join(' · '),
                              host: p.server.displayHost,
                              trailing: _ProbeLabel(p, probing: list.probing),
                              selected: chosen == p.server,
                              onTap: () => _pick(p.server),
                            ),
                        ];
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (list.failure != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: _NoticeBanner(
                                    'Couldn\'t load speedtest.net\'s servers: ${list.failure!.title.toLowerCase()}. '
                                    '${list.probes.length > 1 ? 'Showing the last list.' : 'Cloudflare still works.'}'),
                              ),
                            if (list.loading)
                              const Padding(
                                padding: EdgeInsets.only(bottom: 8),
                                child: LinearProgressIndicator(
                                    minHeight: 2, color: AppColors.accent, backgroundColor: AppColors.line),
                              ),
                            if (!list.loading && list.probes.isEmpty && list.query.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.all(20),
                                child: Text('No server matches "${list.query}"',
                                    textAlign: TextAlign.center,
                                    style: AppText.ui(12, FontWeight.w400, AppColors.text3)),
                              ),
                            Flexible(
                              child: ListView(shrinkWrap: true, children: rows),
                            ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: AppButton(
                  label: 'Close',
                  kind: AppButtonKind.outline,
                  height: 36,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PickerRow extends StatelessWidget {
  const _PickerRow({
    required this.leading,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.host,
    this.trailing,
  });

  final Widget leading;
  final String title;
  final String subtitle;
  final String? host;
  final Widget? trailing;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: selected ? AppColors.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(11),
        child: InkWell(
          borderRadius: BorderRadius.circular(11),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Row(
              children: [
                leading,
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppText.ui(13, FontWeight.w600, selected ? AppColors.accent : AppColors.text)),
                      if (subtitle.isNotEmpty)
                        Text(subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.ui(11.5, FontWeight.w400, AppColors.text2)),
                      if (host != null)
                        Text(host!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.mono(10, FontWeight.w500, AppColors.text3)),
                    ],
                  ),
                ),
                if (trailing != null) ...[const SizedBox(width: 10), trailing!],
                if (selected) ...[
                  const SizedBox(width: 8),
                  const Icon(Icons.check_circle, size: 16, color: AppColors.accent),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ProbeLabel extends StatelessWidget {
  const _ProbeLabel(this.probe, {required this.probing});
  final ServerProbe probe;
  final bool probing;

  @override
  Widget build(BuildContext context) {
    final ms = probe.latency;
    if (ms != null) {
      return Text('${formatLatency(ms)} ms', style: AppText.mono(12, FontWeight.w600, _latencyColor(ms)));
    }
    if (probe.error != null) {
      final failure = SpeedTestFailure.from(probe.error!, server: probe.server);
      return Tooltip(
        message: '${failure.title}\n${failure.detail ?? ''}'.trim(),
        child: Text('No answer', style: AppText.ui(11, FontWeight.w500, AppColors.bad)),
      );
    }
    if (!probing) return const SizedBox.shrink();
    return const SizedBox(
      width: 14,
      height: 14,
      child: CircularProgressIndicator(strokeWidth: 1.6, color: AppColors.text3),
    );
  }
}

// ───────────────────────────── gauge ─────────────────────────────

/// The speedometer, the phase steps and the live throughput chart.
class SpeedGaugeCard extends StatelessWidget {
  const SpeedGaugeCard({super.key, required this.state, this.compact = false});
  final SpeedTestState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final (label, value, unit, color) = switch (s.phase) {
      SpeedPhase.ping => (
          'PING',
          s.pingSamples.isEmpty ? null : s.pingSamples.last,
          'ms',
          AppColors.accent,
        ),
      SpeedPhase.download => ('DOWNLOAD', s.live, 'Mbps', _downColor),
      SpeedPhase.upload => ('UPLOAD', s.live, 'Mbps', _upColor),
      SpeedPhase.done => ('DOWNLOAD', s.download, 'Mbps', _downColor),
      SpeedPhase.failed => ('FAILED', null, 'Mbps', AppColors.bad),
      SpeedPhase.cancelled => ('STOPPED', null, 'Mbps', AppColors.warn),
      SpeedPhase.finding => ('FINDING SERVER', null, 'Mbps', AppColors.accent),
      SpeedPhase.idle => ('READY', null, 'Mbps', AppColors.text3),
    };
    final ping = s.phase == SpeedPhase.ping;
    // Ping reads on its own scale: 0–500 ms, slow at the right.
    final fraction = value == null ? 0.0 : (ping ? (value / 500).clamp(0.0, 1.0) : gaugeFraction(value));
    final text = value == null ? '—' : (ping ? formatLatency(value) : formatMbps(value));

    return AppCard(
      gradient: AppGradients.card,
      radius: 18,
      padding: EdgeInsets.fromLTRB(compact ? 14 : 20, 16, compact ? 14 : 20, compact ? 14 : 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _PhasePill(s),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _statusLine(s),
                  maxLines: 1,
                  textAlign: TextAlign.right,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.ui(11.5, FontWeight.w400, AppColors.text3),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: compact ? 280 : 330),
              child: AspectRatio(
                aspectRatio: 1.32,
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: fraction),
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOut,
                  builder: (context, f, _) => CustomPaint(
                    painter: _GaugePainter(fraction: f, color: color, ticks: !ping),
                    child: Align(
                      alignment: const Alignment(0, 0.12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (s.phase == SpeedPhase.finding)
                            const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.accent),
                            )
                          else
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Text(text,
                                    style: AppText.mono(compact ? 40 : 46, FontWeight.w700,
                                        value == null ? AppColors.text3 : AppColors.text,
                                        height: 1)),
                                const SizedBox(width: 6),
                                Text(unit, style: AppText.ui(14, FontWeight.w500, AppColors.text3)),
                              ],
                            ),
                          const SizedBox(height: 5),
                          Text(label, style: AppText.overline(color)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          _Throughput(state: s),
          const SizedBox(height: 14),
          _PhaseSteps(state: s),
          const SizedBox(height: 16),
          const SpeedRunButton(),
        ],
      ),
    );
  }

  static String _statusLine(SpeedTestState s) {
    switch (s.phase) {
      case SpeedPhase.idle:
        return 'Ping, jitter, download and upload';
      case SpeedPhase.done:
        return 'Used ${formatBytes(s.bytes)} of data';
      case SpeedPhase.failed:
        return s.failure?.title ?? 'Failed';
      case SpeedPhase.cancelled:
        return 'Stopped';
      default:
        return s.status ?? '';
    }
  }
}

class _PhasePill extends StatelessWidget {
  const _PhasePill(this.state);
  final SpeedTestState state;

  @override
  Widget build(BuildContext context) {
    final (text, color) = switch (state.phase) {
      SpeedPhase.idle => ('Ready', AppColors.text2),
      SpeedPhase.done => ('Done', AppColors.good),
      SpeedPhase.failed => ('Failed', AppColors.bad),
      SpeedPhase.cancelled => ('Stopped', AppColors.warn),
      _ => ('Testing', AppColors.accent),
    };
    return Pill(
      label: text,
      dotColor: color,
      textColor: color,
      borderColor: color.withValues(alpha: 0.3),
    );
  }
}

class _GaugePainter extends CustomPainter {
  _GaugePainter({required this.fraction, required this.color, required this.ticks});
  final double fraction;
  final Color color;
  final bool ticks;

  static const _start = math.pi * 5 / 6; // 150°
  static const _sweep = math.pi * 4 / 3; // 240°

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.045;
    final radius = math.min(size.width / 2, size.height / (1 + math.sin(math.pi / 6))) - stroke;
    final center = Offset(size.width / 2, stroke + radius);
    final rect = Rect.fromCircle(center: center, radius: radius);

    canvas.drawArc(
      rect,
      _start,
      _sweep,
      false,
      Paint()
        ..color = AppColors.line2
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round,
    );
    if (fraction > 0.001) {
      canvas.drawArc(
        rect,
        _start,
        _sweep * fraction,
        false,
        Paint()
          ..shader = SweepGradient(
            startAngle: _start,
            endAngle: _start + _sweep,
            colors: [color.withValues(alpha: 0.55), color],
            transform: const GradientRotation(0),
          ).createShader(rect)
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round,
      );
    }

    if (ticks) {
      final last = gaugeTicks.length - 1;
      for (var i = 0; i <= last; i++) {
        final a = _start + _sweep * i / last;
        final label = gaugeTicks[i] >= 1000 ? '1G' : gaugeTicks[i].round().toString();
        final tp = TextPainter(
          text: TextSpan(text: label, style: AppText.mono(size.width * 0.034, FontWeight.w500, AppColors.text3)),
          textDirection: TextDirection.ltr,
        )..layout();
        final r = radius - stroke * 1.9;
        final p = center + Offset(math.cos(a), math.sin(a)) * r;
        tp.paint(canvas, p - Offset(tp.width / 2, tp.height / 2));
      }
    }

    // A knob where the fill ends, like the app's other meters.
    final a = _start + _sweep * fraction.clamp(0.0, 1.0);
    final knob = center + Offset(math.cos(a), math.sin(a)) * radius;
    canvas.drawCircle(knob, stroke * 0.72, Paint()..color = fraction > 0.001 ? AppColors.text : AppColors.text3);
    canvas.drawCircle(
        knob,
        stroke * 0.72,
        Paint()
          ..color = AppColors.card
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke * 0.3);
  }

  @override
  bool shouldRepaint(_GaugePainter old) => old.fraction != fraction || old.color != color || old.ticks != ticks;
}

/// Download (and upload) speed over the test, live.
class _Throughput extends StatelessWidget {
  const _Throughput({required this.state});
  final SpeedTestState state;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final down = s.downloadSeries;
    final up = s.uploadSeries;
    final empty = down.isEmpty && up.isEmpty;
    return SizedBox(
      height: 46,
      child: empty
          ? Center(
              child: Text(
                s.phase == SpeedPhase.idle ? 'Speed over time shows here during the test' : ' ',
                style: AppText.ui(11, FontWeight.w400, AppColors.text3),
              ),
            )
          : CustomPaint(
              painter: _SeriesPainter(down: down, up: up),
              size: Size.infinite,
            ),
    );
  }
}

class _SeriesPainter extends CustomPainter {
  _SeriesPainter({required this.down, required this.up});
  final List<double> down;
  final List<double> up;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawLine(
        Offset(0, size.height - 0.5), Offset(size.width, size.height - 0.5), Paint()..color = AppColors.baseline);
    final peak = [...down, ...up].fold<double>(0, math.max);
    if (peak <= 0) return;
    // Download on the left half, upload on the right, like the phases.
    final half = size.width / 2 - 4;
    _draw(canvas, down, Rect.fromLTWH(0, 0, half, size.height), peak, _downColor);
    if (up.isNotEmpty) _draw(canvas, up, Rect.fromLTWH(half + 8, 0, half, size.height), peak, _upColor);
  }

  void _draw(Canvas canvas, List<double> values, Rect area, double peak, Color color) {
    if (values.length < 2) return;
    // Room for the whole phase (about 50 ticks), so the line grows across.
    final slots = math.max(values.length, 50) - 1;
    final line = Path();
    final fill = Path()..moveTo(area.left, area.bottom);
    for (var i = 0; i < values.length; i++) {
      final x = area.left + area.width * i / slots;
      final y = area.bottom - (values[i] / peak) * (area.height - 4);
      i == 0 ? line.moveTo(x, y) : line.lineTo(x, y);
      fill.lineTo(x, y);
    }
    fill
      ..lineTo(area.left + area.width * (values.length - 1) / slots, area.bottom)
      ..close();
    canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0.02)],
          ).createShader(area));
    canvas.drawPath(
        line,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(_SeriesPainter old) => old.down != down || old.up != up;
}

/// Server → Ping → Download → Upload, each with its own progress.
class _PhaseSteps extends StatelessWidget {
  const _PhaseSteps({required this.state});
  final SpeedTestState state;

  @override
  Widget build(BuildContext context) {
    final s = state;
    const order = [SpeedPhase.finding, SpeedPhase.ping, SpeedPhase.download, SpeedPhase.upload];
    const names = ['Server', 'Ping', 'Download', 'Upload'];
    final current = order.indexOf(s.phase);
    final reached = switch (s.phase) {
      SpeedPhase.done => order.length,
      SpeedPhase.idle => -1,
      SpeedPhase.failed || SpeedPhase.cancelled => _reached(s),
      _ => current,
    };
    return Row(
      children: [
        for (var i = 0; i < order.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (i < reached || s.phase == SpeedPhase.done)
                      const Icon(Icons.check, size: 11, color: AppColors.good)
                    else if (i == current)
                      const StatusDot(AppColors.accent, size: 6)
                    else if (i == reached && (s.phase == SpeedPhase.failed || s.phase == SpeedPhase.cancelled))
                      Icon(Icons.close, size: 11, color: s.phase == SpeedPhase.failed ? AppColors.bad : AppColors.warn)
                    else
                      const StatusDot(AppColors.line2, size: 6),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(names[i],
                          maxLines: 1,
                          overflow: TextOverflow.fade,
                          softWrap: false,
                          style: AppText.ui(10.5, FontWeight.w500, i == current ? AppColors.text : AppColors.text3)),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                i == current && s.phase == SpeedPhase.finding
                    ? const ClipRRect(
                        borderRadius: BorderRadius.all(Radius.circular(2)),
                        child: LinearProgressIndicator(
                            minHeight: 4, color: AppColors.accent, backgroundColor: AppColors.line),
                      )
                    : TrackBar(
                        height: 4,
                        fraction:
                            i < reached || s.phase == SpeedPhase.done ? 1 : (i == current ? (s.progress ?? 0) : 0),
                      ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// How far a stopped test got: the step it stopped in.
  static int _reached(SpeedTestState s) {
    if (s.download == null) return s.ping == null ? (s.server == null ? 0 : 1) : 2;
    return 3;
  }
}

// ───────────────────────────── metrics ─────────────────────────────

/// Ping, jitter, download and upload tiles.
class SpeedMetrics extends StatelessWidget {
  const SpeedMetrics({super.key, required this.state, this.columns = 4});
  final SpeedTestState state;
  final int columns;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final pinging = s.phase == SpeedPhase.ping;
    final tiles = [
      _MetricTile(
        icon: Icons.timer_outlined,
        label: 'Ping',
        value: formatLatency(s.ping ?? (pinging && s.pingSamples.isNotEmpty ? s.pingSamples.reduce(math.min) : null)),
        unit: 'ms',
        caption: s.ping != null
            ? 'fastest of ${s.pingSamples.length}'
            : (pinging ? '${s.pingSamples.length} of 10' : 'round trip'),
        active: pinging,
        color: AppColors.accent,
      ),
      _MetricTile(
        icon: Icons.ssid_chart,
        label: 'Jitter',
        value: formatLatency(s.jitter),
        unit: 'ms',
        caption: 'ping variation',
        active: pinging,
        color: AppColors.accent,
      ),
      _MetricTile(
        icon: Icons.south,
        label: 'Download',
        value: formatMbps(_downloadOf(s)),
        unit: 'Mbps',
        caption: s.download != null
            ? 'final'
            : (s.phase == SpeedPhase.download ? (s.connecting ? 'connecting' : 'live') : 'several connections'),
        active: s.phase == SpeedPhase.download,
        color: _downColor,
      ),
      _MetricTile(
        icon: Icons.north,
        label: 'Upload',
        value: formatMbps(_uploadOf(s)),
        unit: 'Mbps',
        caption: s.upload != null
            ? 'final'
            : (s.phase == SpeedPhase.upload ? (s.connecting ? 'connecting' : 'live') : 'several connections'),
        active: s.phase == SpeedPhase.upload,
        color: _upColor,
      ),
    ];
    const gap = 10.0;
    final rows = <Widget>[];
    for (var i = 0; i < tiles.length; i += columns) {
      if (rows.isNotEmpty) rows.add(const SizedBox(height: gap));
      rows.add(IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var j = i; j < math.min(i + columns, tiles.length); j++) ...[
              if (j > i) const SizedBox(width: gap),
              Expanded(child: tiles[j]),
            ],
          ],
        ),
      ));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.unit,
    required this.caption,
    required this.active,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String value;
  final String unit;
  final String caption;
  final bool active;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final empty = value == '—';
    return AppCard(
      radius: 14,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      borderColor: active ? color.withValues(alpha: 0.55) : AppColors.line,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: empty ? AppColors.text3 : color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(label.toUpperCase(),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: AppText.overline(AppColors.text3)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value,
                    style: AppText.mono(24, FontWeight.w600, empty ? AppColors.text3 : AppColors.text, height: 1.1)),
                const SizedBox(width: 4),
                Text(unit, style: AppText.ui(11, FontWeight.w500, AppColors.text3)),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.ui(10.5, FontWeight.w400, active ? color : AppColors.text3)),
        ],
      ),
    );
  }
}

// ───────────────────────────── banners ─────────────────────────────

class _FailureBanner extends StatelessWidget {
  const _FailureBanner(this.failure);
  final SpeedTestFailure failure;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: AppColors.badSoft,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: AppColors.badBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(Icons.error_outline, size: 16, color: AppColors.bad),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(failure.title, style: AppText.ui(13, FontWeight.w600, AppColors.bad)),
                const SizedBox(height: 3),
                Text(failure.message, style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.45)),
                if (failure.detail != null) ...[
                  const SizedBox(height: 6),
                  GestureDetector(
                    onLongPress: () => Clipboard.setData(ClipboardData(text: failure.detail!)),
                    child: Text(failure.detail!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.mono(10.5, FontWeight.w400, AppColors.text3, height: 1.4)),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: AppColors.warnSoft,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: AppColors.warn.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.info_outline, size: 15, color: AppColors.warn),
          const SizedBox(width: 9),
          Expanded(child: Text(text, style: AppText.ui(11.5, FontWeight.w400, AppColors.text2, height: 1.45))),
        ],
      ),
    );
  }
}

// ───────────────────────────── history ─────────────────────────────

/// The last tests: when, which server, over which connection, and results.
class SpeedHistoryCard extends StatelessWidget {
  const SpeedHistoryCard({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<SpeedTestResult>>(
      stream: bloc.speed.history,
      initialData: bloc.speed.historyValue,
      builder: (context, snapshot) {
        final results = snapshot.data!;
        return AppCard(
          padding: EdgeInsets.fromLTRB(compact ? 14 : 18, 14, compact ? 14 : 18, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Overline('Recent results'),
                  const Spacer(),
                  if (results.isNotEmpty)
                    TextButton(
                      onPressed: bloc.speed.clearHistory,
                      style: TextButton.styleFrom(
                          minimumSize: const Size(0, 28), padding: const EdgeInsets.symmetric(horizontal: 8)),
                      child: Text('Clear', style: AppText.ui(11.5, FontWeight.w500, AppColors.text3)),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              if (results.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 10, 0, 16),
                  child: Text('Your tests show here, with the server and connection they measured.',
                      style: AppText.ui(12, FontWeight.w400, AppColors.text3, height: 1.4)),
                )
              else
                for (var i = 0; i < results.length; i++) ...[
                  if (i > 0) const Divider(height: 1, thickness: 1, color: AppColors.line),
                  _HistoryRow(results[i], compact: compact),
                ],
            ],
          ),
        );
      },
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow(this.r, {this.compact = false});
  final SpeedTestResult r;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final where = [r.server.sponsor, if (r.server.city.isNotEmpty) r.server.city].join(' · ');
    final secondary = [
      if (r.error != null) r.error!,
      formatDayClock(r.at.millisecondsSinceEpoch / 1000),
      if (r.via != null) r.via!,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          _serverMark(r.server, size: 26),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(where,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.ui(12.5, FontWeight.w600, AppColors.text)),
                const SizedBox(height: 2),
                Text(secondary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.ui(10.5, FontWeight.w400, r.error != null ? AppColors.warn : AppColors.text3)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _value(Icons.south, formatMbps(r.download), _downColor),
                  const SizedBox(width: 10),
                  _value(Icons.north, formatMbps(r.upload), _upColor),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                  'ping ${formatLatency(r.ping)} ms'
                  '${r.jitter == null || compact ? '' : ' · jitter ${formatLatency(r.jitter)}'}',
                  style: AppText.ui(10.5, FontWeight.w400, AppColors.text3)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _value(IconData icon, String text, Color color) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: text == '—' ? AppColors.text3 : color),
          const SizedBox(width: 3),
          Text(text, style: AppText.mono(12.5, FontWeight.w600, text == '—' ? AppColors.text3 : AppColors.text)),
        ],
      );
}

// ───────────────────────────── home tile ─────────────────────────────

/// The Home tile: the running test, or the last result and its server. Ping
/// is measured on its own too (Refresh checks it again), so it shows without
/// a test.
class SpeedSummaryCard extends StatelessWidget {
  const SpeedSummaryCard({super.key, this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SpeedTestState>(
      stream: bloc.speed.state,
      initialData: bloc.speed.value,
      builder: (context, snapshot) {
        final s = snapshot.data!;
        return StreamBuilder<List<SpeedTestResult>>(
          stream: bloc.speed.history,
          initialData: bloc.speed.historyValue,
          builder: (context, history) => StreamBuilder<QuickPing>(
            stream: bloc.speed.quickPing,
            initialData: bloc.speed.quickPingValue,
            builder: (context, quick) => _card(s, history.data!.firstOrNull, quick.data!),
          ),
        );
      },
    );
  }

  Widget _card(SpeedTestState s, SpeedTestResult? last, QuickPing quick) {
    // The running (or stopped, or failed) test; else the last result.
    final live = s.running || s.phase == SpeedPhase.failed || s.phase == SpeedPhase.cancelled;
    // Ping: the test's while it runs, else the latest check.
    final ping = s.running ? s.ping : (quick.ms ?? (live ? s.ping : last?.ping));
    final String? pingNote;
    if (s.running) {
      pingNote = null;
    } else if (quick.checking) {
      pingNote = 'checking…';
    } else if (quick.error != null && quick.ms == null) {
      pingNote = quick.error;
    } else if (quick.server != null && quick.server!.id != (live ? s.server : last?.server)?.id) {
      // Where it went, unless the footer already names that server.
      pingNote = [quick.server!.sponsor, if (quick.server!.city.isNotEmpty) quick.server!.city].join(' · ');
    } else {
      pingNote = null;
    }
    final down = live ? _downloadOf(s) : last?.download;
    final up = live ? _uploadOf(s) : last?.upload;
    final server = live ? s.server : last?.server;
    final String footer;
    if (s.running) {
      footer = [if (s.server != null) s.server!.sponsor, s.status ?? 'Testing'].join(' · ');
    } else if (s.phase == SpeedPhase.failed) {
      footer = s.failure?.title ?? 'Failed';
    } else if (s.phase == SpeedPhase.cancelled) {
      footer = [if (server != null) server.sponsor, 'stopped'].join(' · ');
    } else if (last != null) {
      footer = [
        last.server.sponsor,
        if (last.server.city.isNotEmpty) last.server.city,
        _ago(last.at),
      ].join(' · ');
    } else {
      footer = 'Ping, download and upload against a nearby server';
    }
    return AppCard(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.speed, size: 17, color: AppColors.accent),
              const SizedBox(width: 8),
              Text('Speed test', style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
              const Spacer(),
              const SpeedRunButton(expand: false, height: 34, compact: true),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _metric(Icons.timer_outlined, 'Ping', formatLatency(ping), 'ms',
                    note: pingNote, dim: quick.checking && !s.running),
              ),
              Expanded(child: _metric(Icons.south, 'Download', formatMbps(down), 'Mbps')),
              Expanded(child: _metric(Icons.north, 'Upload', formatMbps(up), 'Mbps')),
            ],
          ),
          const SizedBox(height: 12),
          if (s.running) ...[
            _HomeProgress(s),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              if (server != null && !s.running) ...[
                _serverMark(server, size: 14),
                const SizedBox(width: 7),
              ],
              Expanded(
                child: Text(
                  footer,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      AppText.ui(11, FontWeight.w400, s.phase == SpeedPhase.failed ? AppColors.bad : AppColors.text3),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// [note]: a line under the value (where a ping went); [dim]: the value is
  /// being checked again.
  Widget _metric(IconData icon, String label, String value, String unit, {String? note, bool dim = false}) {
    final empty = value == '—';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 14, color: AppColors.text3),
            const SizedBox(width: 6),
            Flexible(
              child: Text(label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.ui(10, FontWeight.w500, AppColors.text3, letterSpacing: 0.5)),
            ),
          ],
        ),
        const SizedBox(height: 6),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(value, style: AppText.mono(24, FontWeight.w600, empty || dim ? AppColors.text3 : AppColors.text)),
              const SizedBox(width: 4),
              Text(unit, style: AppText.ui(12, FontWeight.w500, AppColors.text3)),
            ],
          ),
        ),
        if (note != null) ...[
          const SizedBox(height: 2),
          Text(note,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: AppText.ui(10, FontWeight.w400, AppColors.text3)),
        ],
      ],
    );
  }
}

/// One bar across the whole test: finding, ping, download, upload.
class _HomeProgress extends StatelessWidget {
  const _HomeProgress(this.s);
  final SpeedTestState s;

  @override
  Widget build(BuildContext context) {
    if (s.phase == SpeedPhase.finding) {
      return const ClipRRect(
        borderRadius: BorderRadius.all(Radius.circular(2)),
        child: LinearProgressIndicator(minHeight: 4, color: AppColors.accent, backgroundColor: AppColors.line),
      );
    }
    final (start, span) = switch (s.phase) {
      SpeedPhase.ping => (0.05, 0.1),
      SpeedPhase.download => (0.15, 0.425),
      _ => (0.575, 0.425),
    };
    return TrackBar(height: 4, fraction: start + span * (s.progress ?? 0));
  }
}
