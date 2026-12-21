import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:ir_net/data/known_service.dart';
import 'package:ir_net/data/leak_item.dart';
import 'package:ir_net/main.dart';
import 'package:url_launcher/url_launcher.dart';

import 'components.dart';
import 'theme.dart';

/// [reachable]: sites that answered and services that accept you;
/// [unreachable]: the ones that didn't. Those still being checked count in
/// [total] only.
class LeakCounts {
  const LeakCounts(this.reachable, this.unreachable, this.total);
  final int reachable;
  final int unreachable;
  final int total;

  factory LeakCounts.from(List<LeakItem> items, [List<ServiceStatus> services = const []]) {
    var ok = 0, bad = 0;
    for (final i in items) {
      if (i.status == LeakStatus.passed) ok++;
      if (i.status == LeakStatus.failed) bad++;
    }
    for (final s in services) {
      if (s.state == ServiceState.available) ok++;
      if (s.failed) bad++;
    }
    return LeakCounts(ok, bad, items.length + services.length);
  }
}

/// The Overview tile's status line.
String leakSummaryLine(List<LeakItem> items, List<ServiceStatus> services) {
  if (items.isEmpty && services.isEmpty) return 'No sites monitored';
  final badSites = items.where((i) => i.status == LeakStatus.failed).length;
  final badServices = services.where((s) => s.failed).toList();
  final bad = badSites + badServices.length;
  if (bad == 0) {
    if (services.any((s) => s.state == ServiceState.checking)) return 'Checking services…';
    return services.isEmpty ? 'All sites reachable' : 'No leaks found';
  }
  if (badServices.isEmpty) return '$badSites site${badSites == 1 ? '' : 's'} unreachable · review';
  if (bad == 1) {
    final service = badServices.single;
    return '${service.service.name} ${service.state == ServiceState.blocked ? 'blocked' : 'unreachable'} · review';
  }
  return '$bad possible leaks · review';
}

/// Rebuilds with the monitored sites and the well-known services (none on
/// the web, which can't check them).
class LeakStatusBuilder extends StatelessWidget {
  const LeakStatusBuilder({super.key, required this.builder});
  final Widget Function(BuildContext context, List<LeakItem> sites, List<ServiceStatus> services) builder;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<LeakItem>>(
      stream: bloc.leakChecklist,
      builder: (context, sites) {
        if (kIsWeb) return builder(context, sites.data ?? const [], const []);
        return StreamBuilder<List<ServiceStatus>>(
          stream: bloc.services.statuses,
          initialData: bloc.services.value,
          builder: (context, services) => builder(context, sites.data ?? const [], services.data ?? const []),
        );
      },
    );
  }
}

/// "Add a site to monitor" input. [buttonLabel] null → icon-only add button.
class LeakInputBar extends StatefulWidget {
  const LeakInputBar({super.key, this.buttonLabel});
  final String? buttonLabel;

  @override
  State<LeakInputBar> createState() => _LeakInputBarState();
}

class _LeakInputBarState extends State<LeakInputBar> {
  final _controller = TextEditingController();
  StreamSubscription? _clearSub;

  @override
  void initState() {
    super.initState();
    _clearSub = bloc.clearLeakInput.listen((_) => _controller.clear());
  }

  @override
  void dispose() {
    _clearSub?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _submit() => bloc.onAddLeakItemClick();

  @override
  Widget build(BuildContext context) {
    final iconOnly = widget.buttonLabel == null;
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 50,
            padding: EdgeInsets.only(left: 14, right: iconOnly ? 6 : 14),
            decoration: BoxDecoration(
              color: AppColors.card,
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: AppColors.line2),
            ),
            child: Row(
              children: [
                const Icon(Icons.link, size: 16, color: AppColors.text3),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _controller,
                    onChanged: bloc.onLeakInputChanged,
                    onSubmitted: (_) => _submit(),
                    keyboardType: TextInputType.url,
                    style: AppText.ui(13, FontWeight.w400, AppColors.text),
                    cursorColor: AppColors.accent,
                    decoration: InputDecoration(
                      isCollapsed: true,
                      border: InputBorder.none,
                      hintText: 'https://developer.google.com',
                      hintStyle: AppText.ui(13, FontWeight.w400, AppColors.text3),
                    ),
                  ),
                ),
                if (iconOnly) ...[
                  const SizedBox(width: 6),
                  _addButton(square: true),
                ],
              ],
            ),
          ),
        ),
        if (!iconOnly) ...[
          const SizedBox(width: 12),
          _addButton(square: false),
        ],
      ],
    );
  }

  Widget _addButton({required bool square}) {
    return Material(
      color: AppColors.accent,
      borderRadius: BorderRadius.circular(square ? 11 : 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(square ? 11 : 12),
        onTap: _submit,
        child: square
            ? const SizedBox(
                width: 38,
                height: 38,
                child: Icon(Icons.add, size: 18, color: AppColors.onAccent),
              )
            : Container(
                height: 50,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.add, size: 16, color: AppColors.onAccent),
                    const SizedBox(width: 8),
                    Text(widget.buttonLabel!,
                        style: AppText.ui(13, FontWeight.w600, AppColors.onAccent)),
                  ],
                ),
              ),
      ),
    );
  }
}

/// The monitored-sites list. [compact] = mobile (status under URL).
class LeakList extends StatelessWidget {
  const LeakList({super.key, this.compact = false, @visibleForTesting this.items});
  final bool compact;

  /// Shown instead of the bloc's checklist (tests, screenshots).
  final List<LeakItem>? items;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<LeakItem>>(
      stream: items == null ? bloc.leakChecklist : Stream.value(items!),
      initialData: items,
      builder: (context, snapshot) {
        final items = snapshot.data;
        if (items == null) return const SizedBox.shrink();
        if (items.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text('No sites monitored yet',
                  style: AppText.ui(13, FontWeight.w400, AppColors.text3)),
            ),
          );
        }
        return Column(
          children: [
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                // Keyed by URL so a removed row's state (its open Details) doesn't
                // pass to the row that takes its place.
                child: _LeakRow(key: ValueKey(item.url), item: item, compact: compact),
              ),
          ],
        );
      },
    );
  }
}

class _LeakRow extends StatefulWidget {
  const _LeakRow({super.key, required this.item, required this.compact});
  final LeakItem item;
  final bool compact;

  @override
  State<_LeakRow> createState() => _LeakRowState();
}

class _LeakRowState extends State<_LeakRow> {
  /// Whether the failure's technical message shows. Kept here because the
  /// reason itself goes away while the site is re-checked.
  bool _details = false;

  LeakItem get item => widget.item;
  bool get compact => widget.compact;

  @override
  Widget build(BuildContext context) {
    final failed = item.status == LeakStatus.failed;
    final radius = compact ? 13.0 : 12.0;
    return Material(
      color: failed ? AppColors.badSoft : AppColors.card,
      borderRadius: BorderRadius.circular(radius),
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: () => launchUrl(Uri.parse(item.url)),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 16, vertical: 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: failed ? AppColors.badBorder : AppColors.line),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(padding: const EdgeInsets.only(top: 1), child: _statusTile()),
              SizedBox(width: compact ? 11 : 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.url,
                        style: AppText.mono(compact ? 12.5 : 13, FontWeight.w500, AppColors.text, height: 1.4)),
                    if (_outcome() case final outcome?) ...[
                      const SizedBox(height: 5),
                      outcome,
                    ],
                  ],
                ),
              ),
              if (!compact) ...[
                const SizedBox(width: 14),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(_statusLabel, style: AppText.ui(11, FontWeight.w500, _statusColor)),
                ),
              ],
              const SizedBox(width: 12),
              Padding(padding: const EdgeInsets.only(top: 3), child: _deleteButton()),
            ],
          ),
        ),
      ),
    );
  }

  /// Under the URL: the failure explained, or the response time. On phones
  /// it also carries the status, which wide rows show on the right.
  Widget? _outcome() {
    final failure = item.failure;
    if (item.status == LeakStatus.failed && failure != null) {
      return FailureReason(
          failure: failure, expanded: _details, onToggle: () => setState(() => _details = !_details));
    }
    if (!compact) {
      if (item.status != LeakStatus.passed || item.ms == null) return null;
      return Text('Answered in ${item.ms} ms', style: AppText.ui(11, FontWeight.w400, AppColors.text3));
    }
    final text = switch (item.status) {
      LeakStatus.passed => item.ms == null ? 'Reachable' : 'Reachable · ${item.ms} ms',
      LeakStatus.failed => 'Unreachable · possible leak',
      _ => 'Checking…',
    };
    return Text(text, style: AppText.ui(11, FontWeight.w400, _statusColor));
  }

  Widget _statusTile() {
    switch (item.status) {
      case LeakStatus.passed:
        return const IconTile(
            icon: Icons.check,
            size: 26,
            iconSize: 15,
            radius: 8,
            background: AppColors.goodSoft,
            color: AppColors.good);
      case LeakStatus.failed:
        return const IconTile(
            icon: Icons.close,
            size: 26,
            iconSize: 15,
            radius: 8,
            background: Color(0x24FB6A6A),
            color: AppColors.bad);
      default:
        return const SizedBox(
          width: 26,
          height: 26,
          child: Padding(
            padding: EdgeInsets.all(5),
            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.text3),
          ),
        );
    }
  }

  String get _statusLabel => switch (item.status) {
        LeakStatus.passed => 'Reachable',
        LeakStatus.failed => 'Unreachable',
        _ => 'Checking…',
      };

  Color get _statusColor => switch (item.status) {
        LeakStatus.passed => AppColors.good,
        LeakStatus.failed => AppColors.bad,
        _ => AppColors.text3,
      };

  Widget _deleteButton() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => bloc.onDeleteLeakItemClick(item),
      child: const Padding(
        padding: EdgeInsets.all(2),
        child: Icon(Icons.close, size: 16, color: AppColors.text3),
      ),
    );
  }
}

/// Why a site or service failed: what happened, what it suggests, and the
/// technical message ([detail], else the failure's own) one tap away.
class FailureReason extends StatefulWidget {
  const FailureReason({super.key, required this.failure, this.detail, this.expanded, this.onToggle});
  final LeakFailure failure;
  final String? detail;

  /// Whether the technical message shows, for a parent that keeps this while
  /// the reason comes and goes; it then handles [onToggle]. Null: kept here.
  final bool? expanded;
  final VoidCallback? onToggle;

  @override
  State<FailureReason> createState() => _FailureReasonState();
}

class _FailureReasonState extends State<FailureReason> {
  bool _ownDetails = false;

  bool get _details => widget.expanded ?? _ownDetails;

  void _toggle() {
    final onToggle = widget.onToggle;
    if (widget.expanded != null && onToggle != null) {
      onToggle();
    } else {
      setState(() => _ownDetails = !_ownDetails);
    }
  }

  @override
  Widget build(BuildContext context) {
    final failure = widget.failure;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(_icon(failure.kind), size: 14, color: AppColors.bad),
            const SizedBox(width: 6),
            Flexible(
              child: Text(failure.title, style: AppText.ui(12, FontWeight.w600, AppColors.bad)),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Text(failure.explanation, style: AppText.ui(11.5, FontWeight.w400, AppColors.text2, height: 1.45)),
        const SizedBox(height: 6),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggle,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_details ? 'Hide details' : 'Details', style: AppText.ui(11, FontWeight.w500, AppColors.text3)),
              Icon(_details ? Icons.expand_less : Icons.expand_more, size: 15, color: AppColors.text3),
            ],
          ),
        ),
        if (_details) ...[
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: AppColors.bg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.line2),
            ),
            child: SelectableText(widget.detail ?? failure.detail,
                style: AppText.mono(10.5, FontWeight.w400, AppColors.text2, height: 1.4)),
          ),
        ],
      ],
    );
  }

  static IconData _icon(LeakFailureKind kind) => switch (kind) {
        LeakFailureKind.timeout => Icons.hourglass_empty,
        LeakFailureKind.dns => Icons.dns_outlined,
        LeakFailureKind.reset => Icons.link_off,
        LeakFailureKind.refused => Icons.block,
        LeakFailureKind.network => Icons.wifi_off,
        LeakFailureKind.tls => Icons.gpp_bad_outlined,
        LeakFailureKind.filtered => Icons.report_outlined,
        LeakFailureKind.blocked => Icons.public_off,
        LeakFailureKind.http || LeakFailureKind.other => Icons.error_outline,
      };
}

// ───────────────────────────── well-known services ─────────────────────────────

/// Gemini, ChatGPT and Firebase & Google services: whether each
/// accepts where you appear to be. [compact] = phones.
class ServiceLeakList extends StatelessWidget {
  const ServiceLeakList({super.key, this.compact = false, @visibleForTesting this.statuses});
  final bool compact;

  /// Shown instead of the bloc's (tests, screenshots).
  final List<ServiceStatus>? statuses;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<ServiceStatus>>(
      stream: statuses == null ? bloc.services.statuses : Stream.value(statuses!),
      initialData: statuses ?? bloc.services.value,
      builder: (context, snapshot) {
        return Column(
          children: [
            for (final status in snapshot.data ?? const <ServiceStatus>[])
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _ServiceRow(status: status, compact: compact),
              ),
          ],
        );
      },
    );
  }
}

class _ServiceRow extends StatelessWidget {
  const _ServiceRow({required this.status, required this.compact});
  final ServiceStatus status;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final failed = status.failed;
    final failure = status.failure;
    final seen = status.seen;
    final radius = compact ? 13.0 : 12.0;
    return Material(
      color: failed ? AppColors.badSoft : AppColors.card,
      borderRadius: BorderRadius.circular(radius),
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: () => launchUrl(Uri.parse(status.service.url)),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 16, vertical: 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: failed ? AppColors.badBorder : AppColors.line),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              IconTile(
                icon: _icon(status.service.id),
                size: 30,
                iconSize: 16,
                radius: 9,
                background: failed ? const Color(0x24FB6A6A) : AppColors.accentSoft,
                color: failed ? AppColors.bad : AppColors.accent,
              ),
              SizedBox(width: compact ? 11 : 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(status.service.name,
                                style: AppText.ui(13.5, FontWeight.w600, AppColors.text, height: 1.3)),
                          ),
                          const SizedBox(width: 10),
                          _ServiceStateLabel(status: status),
                        ],
                      ),
                    ),
                    if (seen != null) ...[
                      const SizedBox(height: 4),
                      _SeenFromLine(seen: seen),
                    ],
                    const SizedBox(height: 9),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final probe in status.service.probes)
                          _ProbeChip(probe: probe, result: status.resultFor(probe)),
                      ],
                    ),
                    if (failed && failure != null) ...[
                      const SizedBox(height: 11),
                      FailureReason(failure: failure, detail: _detail()),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The technical side of every failure: where the service sees you from,
  /// then what each failing address answered.
  String _detail() {
    final lines = <String>[];
    final seen = status.seen;
    if (seen != null) lines.add('Seen from ${seen.ip} (${seen.countryCode}) by Cloudflare\'s trace');
    for (final p in status.probes) {
      final failure = p.failure;
      if (p.state == ServiceState.available || failure == null) continue;
      if (lines.isNotEmpty) lines.add('');
      lines.add('${p.probe.method} ${p.probe.url}');
      lines.add(failure.detail);
    }
    return lines.join('\n');
  }

  static IconData _icon(String id) => switch (id) {
        'gemini' => Icons.auto_awesome,
        'chatgpt' => Icons.chat_bubble_outline,
        'google' => Icons.local_fire_department_outlined,
        _ => Icons.public,
      };
}

class _ServiceStateLabel extends StatelessWidget {
  const _ServiceStateLabel({required this.status});
  final ServiceStatus status;

  @override
  Widget build(BuildContext context) {
    final state = status.state;
    final (label, color) = switch (state) {
      ServiceState.available => ('Available', AppColors.good),
      ServiceState.blocked => ('Blocked', AppColors.bad),
      ServiceState.unreachable => ('Unreachable', AppColors.bad),
      ServiceState.checking => ('Checking…', AppColors.text3),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // A re-check keeps the last verdict on screen.
        if (status.refreshing && state != ServiceState.checking) ...[
          const SizedBox(
            width: 10,
            height: 10,
            child: CircularProgressIndicator(strokeWidth: 1.5, color: AppColors.text3),
          ),
          const SizedBox(width: 7),
        ],
        Text(label, style: AppText.ui(11, FontWeight.w500, color, height: 1.6)),
      ],
    );
  }
}

/// Flag, country code and address the service sees.
class _SeenFromLine extends StatelessWidget {
  const _SeenFromLine({required this.seen});
  final SeenFrom seen;

  @override
  Widget build(BuildContext context) {
    final color = seen.isIran ? AppColors.bad : AppColors.text3;
    return Row(
      children: [
        CountryFlagTile(countryCode: seen.countryCode, size: 11, width: 15, iconSize: 11, radius: 2),
        const SizedBox(width: 6),
        Flexible(
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: 'Seen from ${seen.countryCode} · '),
              TextSpan(text: seen.ip, style: AppText.mono(10.5, FontWeight.w400, color)),
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppText.ui(11, FontWeight.w400, color),
          ),
        ),
      ],
    );
  }
}

/// One address of a service, with what it answered.
class _ProbeChip extends StatelessWidget {
  const _ProbeChip({required this.probe, this.result});
  final ServiceProbe probe;
  final ProbeResult? result;

  @override
  Widget build(BuildContext context) {
    final state = result?.state ?? ServiceState.checking;
    final (icon, color) = switch (state) {
      ServiceState.available => (Icons.check, AppColors.good),
      ServiceState.blocked => (Icons.block, AppColors.bad),
      ServiceState.unreachable => (Icons.close, AppColors.bad),
      ServiceState.checking => (Icons.more_horiz, AppColors.text3),
    };
    final failed = state == ServiceState.blocked || state == ServiceState.unreachable;
    final ms = state == ServiceState.available ? result?.ms : null;
    return Container(
      padding: const EdgeInsets.fromLTRB(7, 4, 9, 4),
      decoration: BoxDecoration(
        color: failed ? const Color(0x14FB6A6A) : AppColors.card2,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: failed ? AppColors.badBorder : AppColors.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 5),
          Flexible(
            child: Text(probe.host,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.mono(11, FontWeight.w500, failed ? AppColors.text : AppColors.text2)),
          ),
          if (ms != null) ...[
            const SizedBox(width: 6),
            Text('$ms ms', style: AppText.ui(10.5, FontWeight.w400, AppColors.text3)),
          ],
        ],
      ),
    );
  }
}

/// Overview summary tile: the monitored sites and the well-known services.
class LeakSummaryCard extends StatelessWidget {
  const LeakSummaryCard({super.key, this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return LeakStatusBuilder(
      builder: (context, items, services) {
        final counts = LeakCounts.from(items, services);
        return AppCard(
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.verified_user_outlined, size: 17, color: AppColors.good),
                  const SizedBox(width: 8),
                  Text('Site leaks',
                      style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
                ],
              ),
              const SizedBox(height: 14),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text('${counts.reachable}',
                        style: AppText.ui(30, FontWeight.w700, AppColors.text)),
                    const SizedBox(width: 6),
                    Text('/ ${counts.total} OK',
                        style: AppText.ui(15, FontWeight.w500, AppColors.text3)),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _segments(items, services),
              const SizedBox(height: 9),
              Text(
                leakSummaryLine(items, services),
                style: AppText.ui(
                    11, FontWeight.w400, counts.unreachable == 0 ? AppColors.text3 : AppColors.warn),
              ),
            ],
          ),
        );
      },
    );
  }

  /// One segment per site, then one per service.
  Widget _segments(List<LeakItem> items, List<ServiceStatus> services) {
    final colors = [
      for (final item in items)
        switch (item.status) {
          LeakStatus.passed => AppColors.good,
          LeakStatus.failed => AppColors.bad,
          _ => AppColors.line2,
        },
      for (final service in services)
        switch (service.state) {
          ServiceState.available => AppColors.good,
          ServiceState.blocked || ServiceState.unreachable => AppColors.bad,
          ServiceState.checking => AppColors.line2,
        },
    ];
    if (colors.isEmpty) {
      return Container(
          height: 6,
          decoration:
              BoxDecoration(color: AppColors.line, borderRadius: BorderRadius.circular(3)));
    }
    return Row(
      children: [
        for (final color in colors)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Container(
                height: 6,
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3)),
              ),
            ),
          ),
      ],
    );
  }
}
