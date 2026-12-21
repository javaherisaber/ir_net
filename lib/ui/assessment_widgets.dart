import 'package:flutter/material.dart';
import 'package:ir_net/assessment_bloc.dart';
import 'package:ir_net/data/assessment.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/main.dart';

import 'components.dart';
import 'format.dart';
import 'quality_widgets.dart' show gradeColor;
import 'theme.dart';

/// "Assess connection": one button that checks the monitored sites, ping
/// and speed, then rates the connection 1–10 with a breakdown.
class AssessmentCard extends StatelessWidget {
  const AssessmentCard({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final assessment = bloc.assessment;
    return StreamBuilder<AssessmentState>(
      stream: assessment.state,
      initialData: assessment.value,
      builder: (context, snapshot) {
        final s = snapshot.data ?? const AssessmentState();
        return AppCard(
          padding: EdgeInsets.all(compact ? 16 : 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(s),
              if (s.running) ...[
                const SizedBox(height: 14),
                TrackBar(fraction: s.progress),
                const SizedBox(height: 8),
                Text(s.status ?? 'Working…', style: AppText.ui(12, FontWeight.w500, AppColors.text2)),
              ],
              if (s.phase != AssessmentPhase.idle) ...[
                const SizedBox(height: 16),
                _body(s),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _header(AssessmentState s) {
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Assess connection', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
        const SizedBox(height: 3),
        Text(
          'Checks your monitored sites ${bloc.assessment.rounds} times, then ping, download and upload',
          style: AppText.ui(12, FontWeight.w400, AppColors.text3),
        ),
      ],
    );
    final button = s.running
        ? AppButton(
            label: 'Cancel',
            icon: Icons.close,
            kind: AppButtonKind.danger,
            height: 34,
            expand: compact,
            onPressed: bloc.assessment.cancel,
          )
        : AppButton(
            label: s.phase == AssessmentPhase.idle ? 'Assess' : 'Assess again',
            icon: Icons.fact_check_outlined,
            kind: AppButtonKind.ghostAccent,
            height: 34,
            expand: compact,
            onPressed: bloc.assessment.start,
          );
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [title, const SizedBox(height: 12), button],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [Expanded(child: title), const SizedBox(width: 12), button],
    );
  }

  Widget _body(AssessmentState s) {
    final rows = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PartRow(
          label: 'Site leaks',
          value: _leakText(s),
          score: s.rating?.leaks,
        ),
        _PartRow(
          label: 'Ping',
          value: _pingText(s),
          score: s.rating?.ping,
        ),
        _PartRow(
          label: 'Speed',
          value: _speedText(s),
          score: s.rating?.speed,
          last: true,
        ),
      ],
    );
    final rating = s.rating;
    final verdict = rating != null
        ? _Rating(rating)
        : s.phase == AssessmentPhase.cancelled
            ? Text('Stopped before the end, so there is no rating',
                style: AppText.ui(12.5, FontWeight.w500, AppColors.warn))
            : null;
    if (verdict == null) return rows;
    if (compact || rating == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [verdict, const SizedBox(height: 14), rows],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 150, child: verdict),
        const SizedBox(width: 18),
        Expanded(child: rows),
      ],
    );
  }

  static String _leakText(AssessmentState s) {
    final leaks = s.leaks;
    if (leaks == null) return s.leakNote ?? 'Waiting';
    if (leaks.rounds == 0) return 'Checking ${leaks.sites} sites';
    final sites = leaks.failedSites.length;
    return '${leaks.failures} of ${leaks.checks} checks failed'
        '${sites == 0 ? '' : ' · $sites ${sites == 1 ? 'site' : 'sites'}'}'
        '${leaks.rounds < bloc.assessment.rounds ? ' · ${leaks.rounds} of ${bloc.assessment.rounds} rounds' : ''}';
  }

  static String _pingText(AssessmentState s) {
    final ping = s.ping;
    if (ping == null) return s.pingNote ?? 'Waiting';
    if (ping.received == 0) return 'No answer · ${ping.sent} lost';
    return '${formatMs(ping.ping)} · jitter ${formatMs(ping.jitter)} · loss ${formatPercent(ping.lossPercent, digits: 0)}';
  }

  static String _speedText(AssessmentState s) {
    final speed = s.speed;
    if (speed == null) return s.speedNote ?? 'Waiting';
    String mbps(double? v) => v == null ? '—' : '${v < 10 ? v.toStringAsFixed(1) : v.round()} Mbps';
    final text = '↓ ${mbps(speed.download)} · ↑ ${mbps(speed.upload)}';
    return speed.error == null ? text : '$text · ${speed.error}';
  }
}

class _Rating extends StatelessWidget {
  const _Rating(this.rating);
  final AssessmentRating rating;

  @override
  Widget build(BuildContext context) {
    final color = gradeColor(rating.grade);
    // The grade as a caption under the number: beside it, "10/10" and
    // "Excellent" don't fit the desktop layout's narrow column.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(children: [
            TextSpan(text: '${rating.value}', style: AppText.ui(40, FontWeight.w700, color)),
            TextSpan(text: '/10', style: AppText.ui(16, FontWeight.w600, AppColors.text3)),
          ]),
        ),
        const SizedBox(height: 6),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Pill(
            label: rating.grade.label,
            dotColor: color,
            textColor: color,
            background: switch (rating.grade) {
              QualityGrade.excellent || QualityGrade.good => AppColors.goodSoft,
              QualityGrade.fair => AppColors.warnSoft,
              _ => AppColors.badSoft,
            },
            shrink: true,
          ),
        ),
      ],
    );
  }
}

class _PartRow extends StatelessWidget {
  const _PartRow({required this.label, required this.value, this.score, this.last = false});

  final String label;
  final String value;

  /// 0…1, shown out of 10; null for a part that wasn't rated.
  final double? score;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final score = this.score;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 9),
      decoration: BoxDecoration(
        border: last ? null : const Border(bottom: BorderSide(color: AppColors.line)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 82, child: Text(label, style: AppText.ui(12.5, FontWeight.w600, AppColors.text2))),
          const SizedBox(width: 8),
          Expanded(child: Text(value, style: AppText.mono(11.5, FontWeight.w500, AppColors.text))),
          if (score != null) ...[
            const SizedBox(width: 8),
            Text('${(score * 10).round()}/10', style: AppText.mono(11.5, FontWeight.w600, AppColors.text3)),
          ],
        ],
      ),
    );
  }
}
