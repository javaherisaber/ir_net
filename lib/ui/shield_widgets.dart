import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/main.dart';
import 'package:url_launcher/url_launcher.dart';

import '../shield/shield_device.dart';
import '../shield/shield_monitor.dart';
import '../shield/shield_report.dart';
import '../v2ray/models.dart';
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
              if (report != null) ...[
                const Divider(height: 26),
                for (final check in report.checks)
                  _CheckRow(check, device: shield.device, key: ValueKey('check ${check.name}')),
                const Divider(height: 26),
                Text('Protocol leaks', style: AppText.ui(15, FontWeight.w600, AppColors.text)),
                const SizedBox(height: 4),
                Text(_leakSummary(report), style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
                for (final check in report.protocols)
                  _CheckRow(check, device: shield.device, key: ValueKey('protocol ${check.name}')),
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

/// One finding. Those the user can act on get a "How to fix" link that
/// opens why it matters, the steps, and buttons for the fixes this device
/// can perform.
class _CheckRow extends StatefulWidget {
  const _CheckRow(this.check, {required this.device, super.key});
  final ShieldCheck check;
  final ShieldDevice device;

  @override
  State<_CheckRow> createState() => _CheckRowState();
}

class _CheckRowState extends State<_CheckRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final check = widget.check;
    final help = check.help;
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
              if (help != null) ...[
                const SizedBox(height: 4),
                Semantics(
                  button: true,
                  expanded: _open,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => setState(() => _open = !_open),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.lightbulb_outline, size: 14, color: color),
                        const SizedBox(width: 5),
                        Text('How to fix', style: AppText.ui(12, FontWeight.w600, color)),
                        Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16, color: color),
                      ]),
                    ),
                  ),
                ),
                if (_open) _HelpPanel(help, device: widget.device, color: color),
              ],
            ])),
          ],
        ));
  }
}

class _HelpPanel extends StatelessWidget {
  const _HelpPanel(this.help, {required this.device, required this.color});
  final ShieldHelp help;
  final ShieldDevice device;
  final Color color;

  /// The button for a fix, or null when this device can't perform it.
  (String, IconData, VoidCallback)? _fix(ShieldFix fix) => switch (fix) {
        ShieldFix.tunnelMode => ('Switch to Tunnel mode', Icons.alt_route, () => bloc.v2ray.setMode(VpnMode.tunnel)),
        ShieldFix.locationSettings when device.canOpenLocationSettings => (
            'Open location settings',
            Icons.location_off_outlined,
            device.openLocationSettings
          ),
        ShieldFix.dateTimeSettings when device.canOpenDateTimeSettings => (
            'Open date & time settings',
            Icons.schedule,
            device.openDateTimeSettings
          ),
        ShieldFix.androidVpnSettings => (
            'Open VPN settings',
            Icons.open_in_new,
            () => const MethodChannel('ir_net/xray').invokeMethod('openVpnSettings')
          ),
        ShieldFix.browserLeakTest => (
            'Open browser leak test',
            Icons.open_in_new,
            () => launchUrl(Uri.https('ipleak.net'), mode: LaunchMode.externalApplication)
          ),
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final fixes = help.fixes.map(_fix).whereType<(String, IconData, VoidCallback)>().toList();
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.card2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.line2),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(help.why, style: AppText.ui(12, FontWeight.w400, AppColors.text, height: 1.45)),
        const SizedBox(height: 8),
        for (final (i, step) in help.steps.indexed)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 18, child: Text('${i + 1}.', style: AppText.ui(12, FontWeight.w600, AppColors.text2))),
              Expanded(child: Text(step, style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.45))),
            ]),
          ),
        if (fixes.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final (label, icon, onPressed) in fixes)
              AppButton(label: label, icon: icon, kind: AppButtonKind.outline, height: 34, onPressed: onPressed),
          ]),
        ],
      ]),
    );
  }
}
