import 'package:flutter/material.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/quality_bloc.dart';

import 'components.dart';
import 'format.dart';
import 'theme.dart';

/// Network quality's "Where it breaks": the router, the line around any VPN
/// and the VPN, each with its own health, and which one is to blame.
class PathCheckCard extends StatelessWidget {
  const PathCheckCard({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PathState>(
      stream: bloc.quality.pathState,
      builder: (context, snapshot) {
        final state = snapshot.data;
        if (state == null || !state.supported) return const SizedBox.shrink();
        return AppCard(
          gradient: AppGradients.card,
          padding: EdgeInsets.all(compact ? 16 : 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(child: Overline('Where it breaks')),
                  if (state.running && !state.paused) const _LiveBadge(),
                ],
              ),
              const SizedBox(height: 12),
              _Verdict(state),
              const SizedBox(height: 14),
              _Hops(state),
              const SizedBox(height: 12),
              _footer(state),
            ],
          ),
        );
      },
    );
  }

  Widget _footer(PathState state) {
    final link = state.link;
    final parts = <String>[
      if (link != null) 'Checks tied to ${link.displayName}, around any VPN' else 'Checks tied to Wi-Fi / Ethernet',
      'only while this page is open',
      '≈ ${estimatedPathMegabytesPerHour(bloc.quality.monitor.interval.inSeconds)} MB/hour',
    ];
    final proxy = state.systemProxy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (proxy != null && !state.viaVpn) ...[
          _note(Icons.alt_route,
              'A system proxy is set ($proxy). IRNet\'s checks don\'t go through it, so a VPN app running as a '
              'proxy isn\'t measured here: only the line under it.'),
          const SizedBox(height: 6),
        ],
        _note(Icons.info_outline, parts.join(' · ')),
      ],
    );
  }

  Widget _note(IconData icon, String text) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 13, color: AppColors.text3),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(text, style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.4)),
          ),
        ],
      );
}

/// Rough data cost of the path check while it runs: a STUN round trip each
/// tick (~130 B with headers, no tunnel), a TCP handshake every fifth
/// (~300 B), a DNS query to Iran every thirtieth (~200 B). Router pings stay
/// on the local network.
String estimatedPathMegabytesPerHour(int intervalSeconds) {
  final ticks = 3600 / intervalSeconds;
  final bytes = ticks * 130 + ticks / 5 * 300 + ticks / 30 * 200;
  final mb = bytes / (1024 * 1024);
  return mb < 0.1 ? '0.1' : mb.toStringAsFixed(1);
}

class _LiveBadge extends StatelessWidget {
  const _LiveBadge();

  @override
  Widget build(BuildContext context) {
    return const Pill(
      label: 'LIVE',
      dotColor: AppColors.good,
      textColor: AppColors.accent,
      background: Color(0x1433D6C6),
      borderColor: Color(0x5933D6C6),
    );
  }
}

Color _levelColor(PathLevel level) => switch (level) {
      PathLevel.good => AppColors.good,
      PathLevel.warn => AppColors.warn,
      PathLevel.bad => AppColors.bad,
      PathLevel.info => AppColors.accent,
      PathLevel.measuring => AppColors.text3,
    };

Color _levelSoft(PathLevel level) => switch (level) {
      PathLevel.good => AppColors.goodSoft,
      PathLevel.warn => AppColors.warnSoft,
      PathLevel.bad => AppColors.badSoft,
      PathLevel.info => AppColors.accentSoft,
      PathLevel.measuring => const Color(0x08FFFFFF),
    };

IconData _levelIcon(PathLevel level) => switch (level) {
      PathLevel.good => Icons.check_circle_outline,
      PathLevel.warn => Icons.warning_amber_rounded,
      PathLevel.bad => Icons.error_outline,
      PathLevel.info => Icons.info_outline,
      PathLevel.measuring => Icons.hourglass_empty,
    };

class _Verdict extends StatelessWidget {
  const _Verdict(this.state);
  final PathState state;

  @override
  Widget build(BuildContext context) {
    final check = state.check;
    final PathLevel level;
    final String title;
    final String detail;
    if (!state.running) {
      level = PathLevel.measuring;
      title = 'Paused';
      detail = 'Resume Network quality to check the router, the line and the VPN one by one.';
    } else if (state.paused) {
      level = PathLevel.measuring;
      title = 'Paused';
      detail = 'Checks resume when IRNet is back in front.';
    } else if (check == null) {
      level = PathLevel.measuring;
      title = 'Measuring…';
      detail = 'Finding the Wi-Fi or Ethernet connection under any VPN.';
    } else {
      level = check.diagnosis.level;
      title = check.diagnosis.title;
      detail = check.diagnosis.detail;
    }
    final color = _levelColor(level);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: _levelSoft(level),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: level == PathLevel.bad ? AppColors.badBorder : AppColors.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: level == PathLevel.measuring && state.running && !state.paused
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.text3),
                  )
                : Icon(_levelIcon(level), size: 17, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: AppText.ui(14.5, FontWeight.w700,
                        level == PathLevel.measuring ? AppColors.text2 : AppColors.text)),
                const SizedBox(height: 3),
                Text(detail, style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.45)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One hop as shown: its main value and the lines under it.
class _HopView {
  const _HopView({
    required this.label,
    required this.value,
    required this.color,
    this.sub,
    this.detail,
    this.blamed = false,
    this.icon,
  });

  final String label;
  final String value;
  final Color color;
  final String? sub;
  final String? detail;
  final bool blamed;
  final IconData? icon;
}

Color _healthColor(HopHealth h) => switch (h) {
      HopHealth.ok => AppColors.good,
      HopHealth.weak => AppColors.warn,
      HopHealth.down => AppColors.bad,
      HopHealth.measuring || HopHealth.silent || HopHealth.unavailable || HopHealth.absent => AppColors.text3,
    };

String _numbers(HopReport hop) {
  final parts = <String>[
    if (hop.loss != null) '${formatPercent(hop.loss)} loss',
    if (hop.jitter != null && hop.jitter! >= 10) '${formatMs(hop.jitter)} jitter',
  ];
  return parts.join(' · ');
}

String _value(HopReport hop) => switch (hop.health) {
      HopHealth.ok || HopHealth.weak => formatMs(hop.rtt),
      HopHealth.down => 'Down',
      HopHealth.measuring => 'Measuring…',
      HopHealth.silent => 'No ping reply',
      HopHealth.unavailable => 'Not checked',
      HopHealth.absent => '—',
    };

class _Hops extends StatelessWidget {
  const _Hops(this.state);
  final PathState state;

  List<_HopView> _views() {
    final check = state.check;
    final link = state.link;
    final blame = check?.diagnosis.blame;
    final waiting = check == null;

    // Router.
    final router = check?.router ?? HopReport.measuring;
    final routerDetail = [
      if (link != null) link.displayName,
      if (link?.gateway != null) link!.gateway!.address,
    ].join(' · ');
    final routerView = router.health == HopHealth.absent
        ? _HopView(
            label: 'Router',
            value: link == null ? '—' : 'No router',
            color: AppColors.text3,
            sub: link == null ? null : 'Not on this connection',
            detail: routerDetail.isEmpty ? null : routerDetail,
            icon: Icons.router_outlined,
          )
        : _HopView(
            label: 'Router',
            value: waiting ? 'Measuring…' : _value(router),
            color: _healthColor(router.health),
            sub: router.health == HopHealth.silent
                ? (router.note ?? 'Many routers ignore pings')
                : (router.works
                    ? [_numbers(router), if (router.note != null) router.note!]
                        .where((s) => s.isNotEmpty)
                        .join(' · ')
                        .ifEmpty(null)
                    : router.note),
            detail: routerDetail.isEmpty ? null : routerDetail,
            blamed: blame == PathHop.router,
            icon: Icons.router_outlined,
          );

    // The line, around any VPN.
    final line = check?.line ?? HopReport.measuring;
    final iran = check?.iran ?? HopReport.measuring;
    final iranText = switch (iran.health) {
      HopHealth.ok || HopHealth.weak => 'Iran ${formatMs(iran.rtt)}',
      HopHealth.down => 'Iran: no answer',
      HopHealth.unavailable || HopHealth.absent => null,
      HopHealth.measuring || HopHealth.silent => 'Iran: checking',
    };
    final lineSub = line.works
        ? [_numbers(line), if (line.note != null) line.note!].where((s) => s.isNotEmpty).join(' · ').ifEmpty(null)
        : line.note;
    final lineView = _HopView(
      label: state.viaVpn ? 'Line, around the VPN' : 'Line',
      value: waiting ? 'Measuring…' : _value(line),
      color: _healthColor(line.health),
      sub: lineSub,
      detail: line.health == HopHealth.unavailable ? null : iranText,
      blamed: blame == PathHop.line,
      icon: Icons.public,
    );

    // The VPN.
    final vpn = check?.vpn;
    final vpnDetail = [
      if (state.vpnName != null) state.vpnName!,
      if (state.tunnelName != null) state.tunnelName!,
    ].join(' · ');
    final _HopView vpnView;
    if (!state.viaVpn) {
      vpnView = _HopView(
        label: 'VPN',
        value: 'No VPN',
        color: AppColors.text3,
        sub: state.systemProxy == null ? 'Traffic goes straight out' : 'System proxy: not measured',
        icon: Icons.vpn_lock_outlined,
      );
    } else {
      final hop = vpn ?? HopReport.measuring;
      vpnView = _HopView(
        label: 'VPN',
        value: waiting ? 'Measuring…' : _value(hop),
        color: _healthColor(hop.health),
        sub: hop.works ? _numbers(hop).ifEmpty(null) : hop.note,
        detail: vpnDetail.isEmpty ? null : vpnDetail,
        blamed: blame == PathHop.vpn,
        icon: Icons.vpn_lock_outlined,
      );
    }
    return [routerView, lineView, vpnView];
  }

  @override
  Widget build(BuildContext context) {
    final views = _views();
    return LayoutBuilder(builder: (context, c) {
      if (c.maxWidth < 560) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < views.length; i++) ...[
              if (i > 0)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 2),
                  child: Icon(Icons.south, size: 14, color: AppColors.text3),
                ),
              _HopTile(views[i]),
            ],
          ],
        );
      }
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < views.length; i++) ...[
              if (i > 0)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Center(child: Icon(Icons.east, size: 14, color: AppColors.text3)),
                ),
              Expanded(child: _HopTile(views[i])),
            ],
          ],
        ),
      );
    });
  }
}

class _HopTile extends StatelessWidget {
  const _HopTile(this.view);
  final _HopView view;

  @override
  Widget build(BuildContext context) {
    final v = view;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 11, 10, 11),
      decoration: BoxDecoration(
        color: v.blamed ? _blamedSoft(v.color) : const Color(0x08FFFFFF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: v.blamed ? v.color.withValues(alpha: 0.55) : AppColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (v.icon != null) ...[
                Icon(v.icon, size: 13, color: AppColors.text3),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(v.label.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.ui(9.5, FontWeight.w500, AppColors.text3, letterSpacing: 0.6)),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              StatusDot(v.color, size: 7),
              const SizedBox(width: 7),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(v.value, style: AppText.mono(17, FontWeight.w600, AppColors.text)),
                ),
              ),
            ],
          ),
          if (v.sub != null) ...[
            const SizedBox(height: 4),
            Text(v.sub!, style: AppText.ui(10.5, FontWeight.w400, AppColors.text2, height: 1.35)),
          ],
          if (v.detail != null) ...[
            const SizedBox(height: 3),
            Text(v.detail!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppText.mono(10.5, FontWeight.w500, AppColors.text3)),
          ],
        ],
      ),
    );
  }

  static Color _blamedSoft(Color c) => c.withValues(alpha: 0.08);
}

extension on String {
  String? ifEmpty(String? other) => isEmpty ? other : this;
}
