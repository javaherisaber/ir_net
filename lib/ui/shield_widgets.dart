import 'package:flutter/material.dart';
import 'package:ir_net/main.dart';
import 'package:url_launcher/url_launcher.dart';

import '../shield/shield_monitor.dart';
import '../shield/shield_report.dart';
import 'components.dart';
import 'theme.dart';

/// The Connection shield's state in one line, at the foot of the Home
/// connection card (which opens Connection, where the shield's card is).
class ShieldStatusLine extends StatelessWidget {
  const ShieldStatusLine({super.key, this.monitor, this.trailing});
  final ShieldMonitor? monitor;

  /// Shown at the end of the line ("Details ›" on phones).
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final shield = monitor ?? bloc.shield;
    return ListenableBuilder(
      listenable: shield,
      builder: (_, __) {
        final color = _statusColor(shield);
        return Row(children: [
          Icon(Icons.shield_outlined, size: 16, color: shield.enabled ? color : AppColors.text3),
          const SizedBox(width: 8),
          // One text, so a narrow screen cuts the status's end, not the name.
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: 'Connection shield', style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
                const TextSpan(text: '   '),
                TextSpan(text: shield.status, style: AppText.ui(13, FontWeight.w600, color)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 12), trailing!],
        ]);
      },
    );
  }
}

Color _statusColor(ShieldMonitor shield) => switch (shield.report?.level) {
      'Exposure detected' => AppColors.bad,
      'Needs attention' => AppColors.warn,
      'High protection' => AppColors.good,
      _ => AppColors.text2,
    };

class ShieldCard extends StatelessWidget {
  const ShieldCard({super.key, this.monitor});
  final ShieldMonitor? monitor;

  @override
  Widget build(BuildContext context) {
    final shield = monitor ?? bloc.shield;
    return ListenableBuilder(
        listenable: shield,
        builder: (context, _) {
          final report = shield.report;
          return AppCard(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.shield_outlined, color: AppColors.accent),
              const SizedBox(width: 10),
              Expanded(
                  child: Text('Connection shield', style: AppText.ui(18, FontWeight.w700, AppColors.text))),
              Semantics(
                  label: 'Connection shield',
                  child: Switch.adaptive(
                      value: shield.enabled, onChanged: shield.ready ? shield.setEnabled : null)),
            ]),
            Row(children: [
              Expanded(
                  child: Text(shield.status, style: AppText.ui(16, FontWeight.w600, _statusColor(shield)))),
              TextButton.icon(
                onPressed: shield.canCheckNow ? shield.checkNow : null,
                icon: shield.checking
                    ? const SizedBox.square(dimension: 15, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh, size: 16),
                label: const Text('Check now'),
              ),
            ]),
            const SizedBox(height: 6),
            Text(
                'Checks every 15 minutes while IRNet is active and after connection changes. '
                'IPLeak and Cloudflare see the addresses used by the probes.',
                style: AppText.ui(13, FontWeight.w400, AppColors.text2)),
            if (shield.enabled) ...[
              const Divider(height: 26),
              Row(children: [
                Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Use device location', style: AppText.ui(14, FontWeight.w600, AppColors.text)),
                  Text(shield.locationMessage ?? 'Compare an occasional approximate fix locally.',
                      style: AppText.ui(12, FontWeight.w400, AppColors.text2)),
                ])),
                Semantics(
                    label: 'Use device location',
                    child: Switch.adaptive(
                        value: shield.useLocation,
                        onChanged: shield.requestingLocation ? null : shield.setLocation)),
              ]),
              if (report != null) ...[
                const SizedBox(height: 14),
                for (final check in report.checks) _CheckRow(check),
                const Divider(height: 26),
                Text('Protocol leaks', style: AppText.ui(15, FontWeight.w600, AppColors.text)),
                const SizedBox(height: 4),
                Text(_leakSummary(report), style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
                for (final check in report.protocols) _CheckRow(check),
                const SizedBox(height: 12),
                Text(
                    'Checked ${MaterialLocalizations.of(context).formatShortDate(report.time)} · '
                    '${TimeOfDay.fromDateTime(report.time).format(context)}',
                    style: AppText.ui(12, FontWeight.w400, AppColors.text2)),
              ],
              const SizedBox(height: 8),
              TextButton.icon(
                  icon: const Icon(Icons.open_in_new, size: 15),
                  onPressed: () => launchUrl(Uri.https('ipleak.net'), mode: LaunchMode.externalApplication),
                  label: const Text('Open browser leak test')),
            ],
          ]));
        });
  }

  String _leakSummary(ShieldReport r) {
    final unknown = r.protocols.where((c) => c.finding == ShieldFinding.unknown).length;
    final review = r.protocols.where((c) => c.finding == ShieldFinding.review).length;
    if (unknown == r.protocols.length) {
      return 'Insufficient evidence to count leaks.';
    }
    return [
      '${r.leaks} confirmed in this check',
      if (review > 0) '$review to review',
      if (unknown > 0) '$unknown unverified'
    ].join(' · ');
  }
}

class _CheckRow extends StatelessWidget {
  const _CheckRow(this.check);
  final ShieldCheck check;

  @override
  Widget build(BuildContext context) {
    final (label, icon, color) = switch (check.finding) {
      ShieldFinding.match => ('Consistent', Icons.check_circle_outline, AppColors.good),
      ShieldFinding.review => ('Review', Icons.warning_amber_rounded, AppColors.warn),
      ShieldFinding.exposed => ('Exposed', Icons.gpp_bad_outlined, AppColors.bad),
      ShieldFinding.unknown => ('Unverified', Icons.help_outline, AppColors.text2),
    };
    return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Tooltip(message: label, child: Icon(icon, size: 18, color: color, semanticLabel: label)),
            const SizedBox(width: 9),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(check.name, style: AppText.ui(13, FontWeight.w600, AppColors.text)),
              Text(check.detail, style: AppText.ui(12, FontWeight.w400, AppColors.text2)),
            ])),
          ],
        ));
  }
}
