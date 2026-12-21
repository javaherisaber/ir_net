import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/quality_bloc.dart';

import 'package:ir_net/utils/usage_collectors.dart';

import 'assessment_widgets.dart';
import 'balance_widgets.dart';
import 'call_device_widgets.dart';
import 'call_widgets.dart';
import 'components.dart';
import 'connection_widgets.dart';
import 'contact_widgets.dart';
import 'export_widgets.dart';
import 'leak_widgets.dart';
import 'path_widgets.dart';
import 'quality_widgets.dart';
import 'shield_widgets.dart';
import 'speed_widgets.dart';
import 'theme.dart';
import 'usage_widgets.dart';
import 'vpn_widgets.dart';

/// Overview / Home.
class OverviewSection extends StatelessWidget {
  const OverviewSection({
    super.key,
    this.compact = false,
    this.onOpenConnection,
    this.onOpenVpn,
    this.onOpenLeaks,
    this.onOpenBalance,
    this.onOpenSpeed,
    this.onOpenQuality,
    this.onOpenUsage,
    this.onOpenCalls,
    this.onOpenContact,
  });

  final bool compact;
  final VoidCallback? onOpenConnection;
  final VoidCallback? onOpenVpn;
  final VoidCallback? onOpenLeaks;
  final VoidCallback? onOpenBalance;
  final VoidCallback? onOpenSpeed;
  final VoidCallback? onOpenQuality;
  final VoidCallback? onOpenUsage;

  /// Phones only: the desktop sidebar has Call quality and Contact.
  final VoidCallback? onOpenCalls;
  final VoidCallback? onOpenContact;

  @override
  Widget build(BuildContext context) {
    final gap = compact ? 12.0 : 14.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConnectionHeroCard(compact: compact, onDetails: onOpenConnection),
        SizedBox(height: gap),
        if (!kIsWeb) ...[
          VpnSummaryCard(onTap: onOpenVpn, compact: compact),
          SizedBox(height: gap),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: LeakSummaryCard(onTap: onOpenLeaks)),
            SizedBox(width: gap),
            Expanded(child: BalanceSummaryCard(onTap: onOpenBalance)),
          ],
        ),
        SizedBox(height: gap),
        if (usageUnsupportedReason() == null && !compact)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: QualitySummaryCard(onTap: onOpenQuality)),
                SizedBox(width: gap),
                Expanded(child: UsageSummaryCard(onTap: onOpenUsage)),
              ],
            ),
          )
        else ...[
          QualitySummaryCard(onTap: onOpenQuality),
          if (usageUnsupportedReason() == null) ...[
            SizedBox(height: gap),
            UsageSummaryCard(onTap: onOpenUsage),
          ],
        ],
        SizedBox(height: gap),
        SpeedSummaryCard(onTap: onOpenSpeed),
        if (onOpenCalls != null) ...[
          SizedBox(height: gap),
          CallSummaryCard(onTap: onOpenCalls),
        ],
        if (onOpenContact != null) ...[
          SizedBox(height: gap),
          ContactSummaryCard(onTap: onOpenContact),
        ],
      ],
    );
  }
}

/// Site leaks.
class LeakSection extends StatelessWidget {
  const LeakSection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const Text('Site reachability checks are available in the desktop and mobile apps.');
    return ReloadOnMount(
      // Opening the section re-checks services whose result is older than this.
      onReload: () => bloc.services.check(maxAge: const Duration(seconds: 30)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            children: [
              Overline('Well-known services'),
              Spacer(),
              _ServicesAvailableLabel(),
            ],
          ),
          const SizedBox(height: 12),
          ServiceLeakList(compact: compact),
          const SizedBox(height: 4),
          const _ServicesFootnote(),
          const SizedBox(height: 26),
          LeakInputBar(buttonLabel: compact ? null : 'Add site'),
          const SizedBox(height: 14),
          const Row(
            children: [
              Overline('Monitored sites'),
              Spacer(),
              _LeakReachableLabel(),
            ],
          ),
          const SizedBox(height: 12),
          LeakList(compact: compact),
          const SizedBox(height: 4),
          Row(
            children: [
              const Icon(Icons.refresh, size: 12, color: AppColors.text3),
              const SizedBox(width: 7),
              StreamBuilder<int>(
                stream: bloc.leakCheckInterval,
                builder: (context, snapshot) => Text(
                    'Re-checked automatically every '
                    '${snapshot.data ?? AppSharedPreferences.defaultLeakCheckInterval}s',
                    style: AppText.ui(11, FontWeight.w400, AppColors.text3)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ServicesAvailableLabel extends StatelessWidget {
  const _ServicesAvailableLabel();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: bloc.services.statuses,
      initialData: bloc.services.value,
      builder: (context, snapshot) {
        final counts = LeakCounts.from(const [], snapshot.data ?? const []);
        return Text('${counts.reachable} of ${counts.total} available',
            style: AppText.ui(11, FontWeight.w500, AppColors.text3));
      },
    );
  }
}

/// When services are checked, and a way to check them now.
class _ServicesFootnote extends StatelessWidget {
  const _ServicesFootnote();

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 2),
          child: Icon(Icons.refresh, size: 12, color: AppColors.text3),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text('Checked every 2 minutes, and right away when the VPN or network changes',
              style: AppText.ui(11, FontWeight.w400, AppColors.text3)),
        ),
        const SizedBox(width: 12),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => bloc.services.check(maxAge: Duration.zero),
          child: Text('Check now', style: AppText.ui(11, FontWeight.w600, AppColors.accent)),
        ),
      ],
    );
  }
}

class _LeakReachableLabel extends StatelessWidget {
  const _LeakReachableLabel();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: bloc.leakChecklist,
      builder: (context, snapshot) {
        final counts = LeakCounts.from(snapshot.data ?? const []);
        return Text('${counts.reachable} of ${counts.total} reachable',
            style: AppText.ui(11, FontWeight.w500, AppColors.text3));
      },
    );
  }
}

/// Connection details.
class ConnectionSection extends StatelessWidget {
  const ConnectionSection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const ShieldCard(),
      const SizedBox(height: 14),
      ConnectionDetails(compact: compact),
    ]);
  }
}

/// Kerio control: balance + Kerio account.
class BalanceSection extends StatelessWidget {
  const BalanceSection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BalanceHeroCard(compact: true),
          SizedBox(height: 14),
          KerioAccountCard(),
        ],
      );
    }
    return const Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(flex: 6, child: BalanceHeroCard(showFooter: true)),
        SizedBox(width: 14),
        Expanded(flex: 5, child: KerioAccountCard()),
      ],
    );
  }
}

/// Speed test.
class SpeedSection extends StatelessWidget {
  const SpeedSection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    const view = SpeedTestView();
    if (compact) return view;
    // Two columns on desktop (gauge | server and history), capped so they
    // don't drift apart on very wide windows.
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1100),
        child: view,
      ),
    );
  }
}

/// Network quality: live probes, server comparison and history.
class QualitySection extends StatefulWidget {
  const QualitySection({super.key, this.compact = false});
  final bool compact;

  @override
  State<QualitySection> createState() => _QualitySectionState();
}

class _QualitySectionState extends State<QualitySection> {
  // The cards "Copy screenshot" puts in its image.
  final _liveCard = GlobalKey();
  final _pathCard = GlobalKey();
  final _historyCard = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return ReloadOnMount(
      onReload: bloc.quality.reload,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (QualityBloc.isSupported) ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [QualityScreenshotButton(cards: [_liveCard, _pathCard, _historyCard])],
            ),
            const SizedBox(height: 12),
          ],
          RepaintBoundary(key: _liveCard, child: QualityLiveCard(compact: widget.compact)),
          if (bloc.quality.path != null) ...[
            const SizedBox(height: 14),
            RepaintBoundary(key: _pathCard, child: PathCheckCard(compact: widget.compact)),
          ],
          // Its site checks, ping probes and speed test all need native
          // sockets, so the web build leaves it out.
          if (!kIsWeb) ...[
            const SizedBox(height: 14),
            AssessmentCard(compact: widget.compact),
          ],
          const SizedBox(height: 18),
          const QualityFilterBar(),
          const SizedBox(height: 12),
          const QualityCompareCard(),
          const SizedBox(height: 14),
          RepaintBoundary(key: _historyCard, child: const QualityHistoryCard()),
        ],
      ),
    );
  }
}

/// Call quality: the microphone, speaker and camera, what the connection
/// gives calls, and a monitor to keep running during a real call.
class CallQualitySection extends StatelessWidget {
  const CallQualitySection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DeviceCheckCard(compact: compact),
        const SizedBox(height: 14),
        CallQualityCard(compact: compact),
        const SizedBox(height: 14),
        CallMonitorCard(compact: compact),
      ],
    );
    if (compact) return body;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1100), child: body),
    );
  }
}

/// Data usage per app, domain and country.
class UsageSection extends StatelessWidget {
  const UsageSection({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return ReloadOnMount(
      onReload: bloc.usage.reload,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const UsageFilterBar(),
          const SizedBox(height: 14),
          const UsageStatusBanner(),
          UsageOverviewCard(compact: compact),
          const SizedBox(height: 14),
          const UsageBreakdownCard(),
        ],
      ),
    );
  }
}
