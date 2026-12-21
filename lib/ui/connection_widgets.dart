import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/cmd.dart';
import 'package:ir_net/utils/system_shortcuts.dart';

import '../shield/shield_monitor.dart';
import 'components.dart';
import 'frame_safe.dart';
import 'shield_widgets.dart';
import 'theme.dart';

/// Parsed view of `bloc.ipLookupResult` (ip-api.com's shape, whichever
/// service answered: see utils/ip_lookup.dart).
class ConnectionInfo {
  const ConnectionInfo({
    this.country,
    this.countryCode,
    this.region,
    this.city,
    this.isp,
    this.ip,
  });

  final String? country;
  final String? countryCode;
  final String? region;
  final String? city;
  final String? isp;
  final String? ip;

  factory ConnectionInfo.fromJson(dynamic json) {
    if (json is! Map) return const ConnectionInfo();
    String? s(dynamic v) => (v == null || '$v'.isEmpty) ? null : '$v';
    return ConnectionInfo(
      country: s(json['country']),
      countryCode: s(json['countryCode']),
      region: s(json['regionName']),
      city: s(json['city']),
      isp: s(json['isp']),
      ip: s(json['query']),
    );
  }

  bool get hasData => country != null;
  bool get isIran => countryCode == null ? country == 'Iran' : countryCode!.toUpperCase() == 'IR';

  /// "Enschede · Overijssel" – the parts that are present.
  String get place => [city, region].whereType<String>().where((e) => e.isNotEmpty).join(' · ');
}

/// The connection stats as plain text lines ("Public IP: 1.2.3.4", ...), for
/// "Copy all". Unknown values are left out.
String connectionSummary(ConnectionInfo info, LocalNetworksResult? net) {
  final dns = net?.dns.where((e) => e.isNotEmpty).toList() ?? const <String>[];
  final country = info.country == null
      ? null
      : (info.countryCode == null ? info.country : '${info.country} (${info.countryCode})');
  return [
    if (info.ip != null) 'Public IP: ${info.ip}',
    if (country != null) 'Country: $country',
    if (info.region != null) 'Region: ${info.region}',
    if (info.city != null) 'City: ${info.city}',
    if (info.isp != null) 'Network: ${info.isp}',
    if (dns.isNotEmpty) 'DNS: ${dns.join(', ')}',
    for (final inf in net?.interfaces ?? const <NetworkInterface>[]) 'Local IP: ${inf.interfaceName} ${inf.ipv4}',
  ].join('\n');
}

enum VpnState { checking, protected, exposed }

VpnState vpnStateOf(ConnectionInfo info) {
  if (!info.hasData) return VpnState.checking;
  return info.isIran ? VpnState.exposed : VpnState.protected;
}

/// Header chip ("The Netherlands · Enschede" + status dot) used on desktop.
class ConnectionChip extends StatelessWidget {
  const ConnectionChip({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: bloc.ipLookupResult,
      builder: (context, snapshot) {
        final info = ConnectionInfo.fromJson(snapshot.data);
        final state = vpnStateOf(info);
        final label = info.hasData
            ? [info.country, info.city].whereType<String>().join(' · ')
            : 'Checking connection…';
        final dot = switch (state) {
          VpnState.protected => AppColors.good,
          VpnState.exposed => AppColors.bad,
          VpnState.checking => AppColors.warn,
        };
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: BoxDecoration(
            color: AppColors.card,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: AppColors.line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CountryFlagTile(
                countryCode: info.countryCode,
                size: 15,
                width: 20,
                iconSize: 15,
                radius: 3,
              ),
              const SizedBox(width: 9),
              Text(label, style: AppText.ui(13, FontWeight.w500, AppColors.text2)),
              const SizedBox(width: 9),
              StatusDot(dot, size: 6),
            ],
          ),
        );
      },
    );
  }
}

/// Big "Connected from" banner. [compact] = mobile vertical layout. Its IP,
/// DNS, country, place and ISP copy on click; the rest opens [onDetails].
class ConnectionHeroCard extends StatelessWidget {
  const ConnectionHeroCard({
    super.key,
    this.compact = false,
    this.onDetails,
    @visibleForTesting this.testLookup,
    @visibleForTesting this.testNetwork,
    @visibleForTesting this.testShield,
  });

  final bool compact;
  final VoidCallback? onDetails;

  /// Used instead of the bloc's streams (tests, screenshots).
  final Map<String, dynamic>? testLookup;
  final LocalNetworksResult? testNetwork;
  final ShieldMonitor? testShield;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: testLookup == null ? bloc.ipLookupResult : Stream.value(testLookup),
      initialData: testLookup,
      builder: (context, snapshot) {
        final info = ConnectionInfo.fromJson(snapshot.data);
        return compact ? _compact(info) : _wide(info);
      },
    );
  }

  Widget _countryLine(ConnectionInfo info, double size) {
    return Row(
      children: [
        Flexible(
          child: _CopyableValue(
            copy: info.country,
            iconOnHover: true,
            child: Text(
              info.country ?? 'Detecting…',
              style: AppText.ui(size, FontWeight.w700, AppColors.text, height: 1),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (info.countryCode != null) ...[
          const SizedBox(width: 8),
          CodeBadge(info.countryCode!),
        ],
      ],
    );
  }

  Widget _wide(ConnectionInfo info) {
    return AppCard(
      gradient: AppGradients.card,
      padding: const EdgeInsets.all(22),
      onTap: onDetails,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _wideTop(info),
          const SizedBox(height: 18),
          Container(height: 1, color: AppColors.line),
          const SizedBox(height: 14),
          ShieldStatusLine(monitor: testShield),
        ],
      ),
    );
  }

  /// Flag, where the traffic comes out, and the public IP and DNS. The place
  /// and the ISP are separate lines, so each copies on its own.
  Widget _wideTop(ConnectionInfo info) {
    return Row(
      children: [
        CountryFlagTile(
          countryCode: info.countryCode,
          size: 56,
          iconSize: 28,
          radius: 16,
        ),
        const SizedBox(width: 20),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Overline('Connected from'),
              const SizedBox(height: 6),
              _countryLine(info, 24),
              const SizedBox(height: 5),
              _CopyableValue(
                copy: info.place.isEmpty ? null : info.place,
                iconOnHover: true,
                child: Text(
                  info.place.isEmpty ? (info.isp == null ? 'Resolving location…' : '—') : info.place,
                  style: AppText.ui(13, FontWeight.w400, AppColors.text2),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (info.isp != null) ...[
                const SizedBox(height: 2),
                _CopyableValue(
                  copy: info.isp,
                  iconOnHover: true,
                  iconSize: 12,
                  child: Text(
                    info.isp!,
                    style: AppText.ui(12, FontWeight.w400, AppColors.text3),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 16),
        _IpDnsSummary(ip: info.ip, testNetwork: testNetwork),
        if (onDetails != null) ...[
          const SizedBox(width: 10),
          const Icon(Icons.chevron_right, size: 20, color: AppColors.text3),
        ],
      ],
    );
  }

  Widget _compact(ConnectionInfo info) {
    return AppCard(
      gradient: AppGradients.card,
      radius: 18,
      padding: const EdgeInsets.all(16),
      onTap: onDetails,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CountryFlagTile(countryCode: info.countryCode, size: 42, iconSize: 22),
              const SizedBox(width: 12),
              Flexible(child: _IpDnsSummary(ip: info.ip, testNetwork: testNetwork)),
            ],
          ),
          const SizedBox(height: 14),
          const Overline('Connected from'),
          const SizedBox(height: 6),
          _countryLine(info, 21),
          const SizedBox(height: 4),
          _CopyableValue(
            copy: info.place.isEmpty ? null : info.place,
            iconOnHover: true,
            child: Text(
              info.place.isEmpty ? 'Resolving location…' : info.place,
              style: AppText.ui(13, FontWeight.w400, AppColors.text2),
            ),
          ),
          const SizedBox(height: 14),
          Container(height: 1, color: AppColors.line),
          const SizedBox(height: 14),
          const Overline('ISP'),
          const SizedBox(height: 2),
          // Long ISP names ("Iran Telecommunication Company PJS") end in "…".
          _CopyableValue(
            copy: info.isp,
            iconOnHover: true,
            child: Text(info.isp ?? '—',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.mono(13, FontWeight.w500, AppColors.text)),
          ),
          const SizedBox(height: 14),
          Container(height: 1, color: AppColors.line),
          const SizedBox(height: 12),
          ShieldStatusLine(
            monitor: testShield,
            // The whole card opens the details (the shield's card is there);
            // this just says so.
            trailing: onDetails == null
                ? null
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Details', style: AppText.ui(12, FontWeight.w500, AppColors.text3)),
                      const Icon(Icons.chevron_right, size: 16, color: AppColors.text3),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

/// Public IP and DNS servers, right-aligned, for the "Connected from" tile.
/// Every DNS server gets its own line; iOS has none to show. Each value
/// copies on click.
class _IpDnsSummary extends StatelessWidget {
  const _IpDnsSummary({required this.ip, this.testNetwork});
  final String? ip;
  final LocalNetworksResult? testNetwork;

  @override
  Widget build(BuildContext context) {
    final showDns = !kIsWeb && !Platform.isIOS;
    return StreamBuilder<LocalNetworksResult>(
      stream: testNetwork == null ? bloc.localNetwork : Stream.value(testNetwork!),
      initialData: testNetwork,
      builder: (context, snapshot) {
        final dns = snapshot.data?.dns.where((e) => e.isNotEmpty).toList() ?? const <String>[];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _row('Public IP', [ip ?? '—']),
            if (showDns) ...[
              const SizedBox(height: 8),
              _row('DNS', dns.isEmpty ? const ['—'] : dns),
            ],
          ],
        );
      },
    );
  }

  Widget _row(String label, List<String> values) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 3), child: Overline(label)),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final v in values)
                _CopyableValue(
                  copy: v == '—' ? null : v.replaceAll(' (Private DNS)', ''),
                  iconSize: 12,
                  child: Text(v, style: AppText.mono(13, FontWeight.w500, AppColors.text), textAlign: TextAlign.right),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The Connection details screen: where you appear (with the public IP),
/// the location facts, DNS servers and this device's local addresses. Every
/// value copies on click, and "Copy all" copies them all as text lines.
/// [compact] = phone layout (stacked).
class ConnectionDetails extends StatelessWidget {
  const ConnectionDetails({
    super.key,
    this.compact = false,
    @visibleForTesting this.testLookup,
    @visibleForTesting this.testNetwork,
    @visibleForTesting this.testShortcuts,
  });

  final bool compact;

  /// Used instead of the bloc's streams (tests, screenshots).
  final Map<String, dynamic>? testLookup;
  final LocalNetworksResult? testNetwork;
  final SystemShortcuts? testShortcuts;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: testLookup == null ? bloc.ipLookupResult : Stream.value(testLookup),
      initialData: testLookup,
      builder: (context, ipSnap) {
        final info = ConnectionInfo.fromJson(ipSnap.data);
        return StreamBuilder<LocalNetworksResult>(
          stream: testNetwork == null ? bloc.localNetwork : Stream.value(testNetwork!),
          initialData: testNetwork,
          builder: (context, netSnap) {
            final net = netSnap.data;
            final address = _AddressCard(info: info, summary: connectionSummary(info, net), compact: compact);
            final location = _LocationCard(info: info);
            final dns = _DnsCard(net: net);
            final local = _LocalNetworkCard(net: net);
            final shortcuts = testShortcuts ?? SystemShortcuts.device;
            const gap = SizedBox(height: 14);
            if (compact) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  address, gap, location, gap, dns, gap, local,
                  if (shortcuts.entries.isNotEmpty) ...[gap, SystemShortcutsCard(shortcuts: shortcuts)],
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                address,
                gap,
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: location),
                    const SizedBox(width: 14),
                    Expanded(child: Column(children: [dns, gap, local])),
                  ],
                ),
                if (shortcuts.entries.isNotEmpty) ...[gap, SystemShortcutsCard(shortcuts: shortcuts)],
              ],
            );
          },
        );
      },
    );
  }
}

/// Copies [value] and says so, naming it [label] when given (for long or
/// multi-line text).
Future<void> copyToClipboard(BuildContext context, String value, {String? label}) async {
  await Clipboard.setData(ClipboardData(text: value));
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.hideCurrentSnackBar();
  messenger?.showSnackBar(SnackBar(
    content: Row(
      children: [
        const Icon(Icons.check_circle_outline, size: 16, color: AppColors.good),
        const SizedBox(width: 9),
        Flexible(
          child: Text.rich(
            TextSpan(children: [
              const TextSpan(text: 'Copied '),
              if (label != null)
                TextSpan(text: label)
              else
                TextSpan(text: value, style: AppText.mono(12.5, FontWeight.w600, AppColors.text)),
            ]),
            style: AppText.ui(12.5, FontWeight.w500, AppColors.text),
          ),
        ),
      ],
    ),
    duration: const Duration(seconds: 2),
    backgroundColor: AppColors.card2,
    behavior: SnackBarBehavior.floating,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(11),
      side: const BorderSide(color: AppColors.line2),
    ),
  ));
}

/// A card's title row: icon, title and an optional one-line caption.
class _CardTitle extends StatelessWidget {
  const _CardTitle(this.icon, this.title, {this.caption});
  final IconData icon;
  final String title;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: AppColors.accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppText.ui(14, FontWeight.w600, AppColors.text)),
                if (caption != null) ...[
                  const SizedBox(height: 2),
                  Text(caption!, style: AppText.ui(11.5, FontWeight.w400, AppColors.text3, height: 1.35)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One line of a details card. With [copy], the whole line copies that
/// value on click and shows a copy icon, brighter on hover.
class _DetailRow extends StatefulWidget {
  const _DetailRow({this.leading, required this.title, this.subtitle, this.value, this.copy, this.mono = false});
  final Widget? leading;
  final String title;
  final String? subtitle;
  final String? value;
  final String? copy;
  final bool mono;

  @override
  State<_DetailRow> createState() => _DetailRowState();
}

class _DetailRowState extends State<_DetailRow> with FrameSafeState {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final value = w.value;
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
      child: Row(
        children: [
          if (w.leading != null) ...[w.leading!, const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(w.title,
                    style: AppText.ui(value == null ? 13 : 12, value == null ? FontWeight.w500 : FontWeight.w400,
                        value == null ? AppColors.text : AppColors.text3)),
                if (w.subtitle != null) ...[
                  const SizedBox(height: 1),
                  Text(w.subtitle!, style: AppText.mono(10.5, FontWeight.w400, AppColors.text3)),
                ],
              ],
            ),
          ),
          if (value != null) ...[
            const SizedBox(width: 12),
            // Right-aligned, so values (and copy icons) line up at the edge.
            Expanded(
              flex: 2,
              child: Text(
                value,
                textAlign: TextAlign.right,
                style: w.mono
                    ? AppText.mono(13, FontWeight.w500, AppColors.text)
                    : AppText.ui(13, FontWeight.w500, AppColors.text),
              ),
            ),
          ],
          if (w.copy != null) ...[
            const SizedBox(width: 10),
            Icon(Icons.copy_rounded, size: 14, color: _hover ? AppColors.accent : AppColors.text3),
          ],
        ],
      ),
    );
    if (w.copy == null) return row;
    return Tooltip(
      message: 'Copy ${w.copy}',
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        onTap: () => copyToClipboard(context, w.copy!),
        onHover: (h) => setStateSoon(() => _hover = h),
        hoverColor: AppColors.card2,
        child: row,
      ),
    );
  }
}

const _divider = Divider(height: 1, thickness: 1, indent: 18, endIndent: 18, color: AppColors.line);

/// Where you appear: flag, country, place and ISP, with the public IP and
/// "Copy all" ([summary]).
class _AddressCard extends StatelessWidget {
  const _AddressCard({required this.info, required this.summary, required this.compact});
  final ConnectionInfo info;
  final String summary;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final place = [info.city, info.region].whereType<String>().where((e) => e.isNotEmpty).join(', ');
    final who = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Overline('You appear in'),
        const SizedBox(height: 6),
        Row(
          children: [
            Flexible(
              child: _CopyableValue(
                copy: info.country,
                iconOnHover: true,
                child: Text(info.country ?? 'Detecting…',
                    overflow: TextOverflow.ellipsis,
                    style: AppText.ui(compact ? 21 : 24, FontWeight.w700, AppColors.text, height: 1)),
              ),
            ),
            if (info.countryCode != null) ...[const SizedBox(width: 8), CodeBadge(info.countryCode!)],
          ],
        ),
        const SizedBox(height: 6),
        _CopyableValue(
          copy: place.isEmpty ? null : place,
          iconOnHover: true,
          child: Text(place.isEmpty ? 'Resolving location…' : place,
              style: AppText.ui(13, FontWeight.w400, AppColors.text2)),
        ),
        if (info.isp != null) ...[
          const SizedBox(height: 2),
          _CopyableValue(
            copy: info.isp,
            iconOnHover: true,
            iconSize: 12,
            child: Text(info.isp!, style: AppText.ui(12, FontWeight.w400, AppColors.text3)),
          ),
        ],
      ],
    );
    final copyAll = AppButton(
      label: 'Copy all',
      icon: Icons.copy_all_rounded,
      kind: AppButtonKind.outline,
      height: 32,
      onPressed: summary.isEmpty ? null : () => copyToClipboard(context, summary, label: 'connection details'),
    );
    final ip = _PublicIp(ip: info.ip, compact: compact);
    return AppCard(
      gradient: AppGradients.card,
      radius: compact ? 18 : 16,
      padding: EdgeInsets.all(compact ? 16 : 22),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CountryFlagTile(countryCode: info.countryCode, size: 42, iconSize: 22),
                    const SizedBox(width: 14),
                    Expanded(child: who),
                  ],
                ),
                const SizedBox(height: 14),
                Container(height: 1, color: AppColors.line),
                const SizedBox(height: 12),
                Row(children: [Expanded(child: ip), const SizedBox(width: 10), copyAll]),
              ],
            )
          : Row(
              children: [
                CountryFlagTile(countryCode: info.countryCode, size: 56, iconSize: 28, radius: 16),
                const SizedBox(width: 20),
                Expanded(child: who),
                const SizedBox(width: 20),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [ip, const SizedBox(height: 10), copyAll],
                ),
              ],
            ),
    );
  }
}

/// The public IP, large, copied on click.
class _PublicIp extends StatelessWidget {
  const _PublicIp({required this.ip, required this.compact});
  final String? ip;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final ip = this.ip;
    final text = Text(ip ?? '—', style: AppText.mono(compact ? 18 : 20, FontWeight.w700, AppColors.text));
    final tappable = ip == null
        ? text
        : _CopyableValue(
            copy: ip,
            iconSize: 15,
            gap: 8,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: text,
          );
    if (compact) {
      return Row(
        children: [
          const Overline('Public IP'),
          const SizedBox(width: 10),
          Expanded(child: Align(alignment: Alignment.centerLeft, child: tappable)),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        const Padding(padding: EdgeInsets.only(right: 6), child: Overline('Public IP')),
        const SizedBox(height: 4),
        tappable,
      ],
    );
  }
}

/// [child] (a value's text) that copies [copy] on click, with a copy icon
/// that brightens on hover. With [iconOnHover] the icon only shows on hover
/// (its space is kept, so nothing moves); touch screens still copy on tap.
/// Without [copy] (value unknown) it is just [child].
class _CopyableValue extends StatefulWidget {
  const _CopyableValue({
    required this.copy,
    required this.child,
    this.iconSize = 13,
    this.gap = 6,
    this.iconOnHover = false,
    this.padding = EdgeInsets.zero,
  });
  final String? copy;
  final Widget child;
  final double iconSize;
  final double gap;
  final bool iconOnHover;
  final EdgeInsets padding;

  @override
  State<_CopyableValue> createState() => _CopyableValueState();
}

class _CopyableValueState extends State<_CopyableValue> with FrameSafeState {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final copy = widget.copy;
    if (copy == null) return widget.child;
    final icon = Icon(Icons.copy_rounded, size: widget.iconSize, color: _hover ? AppColors.accent : AppColors.text3);
    return Tooltip(
      message: 'Copy $copy',
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => copyToClipboard(context, copy),
        onHover: (h) => setStateSoon(() => _hover = h),
        hoverColor: AppColors.card2,
        child: Padding(
          padding: widget.padding,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: widget.child),
              SizedBox(width: widget.gap),
              widget.iconOnHover ? Opacity(opacity: _hover ? 1 : 0, child: icon) : icon,
            ],
          ),
        ),
      ),
    );
  }
}

class _LocationCard extends StatelessWidget {
  const _LocationCard({required this.info});
  final ConnectionInfo info;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[
      _DetailRow(
        title: 'Country',
        value: info.country ?? '—',
        copy: info.country,
        leading: CountryFlagTile(countryCode: info.countryCode, size: 16, width: 22, iconSize: 14, radius: 3),
      ),
      _DetailRow(
          title: 'Region', value: info.region ?? '—', copy: info.region, leading: _rowIcon(Icons.map_outlined)),
      _DetailRow(
          title: 'City', value: info.city ?? '—', copy: info.city, leading: _rowIcon(Icons.location_city_outlined)),
      _DetailRow(
          title: 'Network', value: info.isp ?? '—', copy: info.isp, leading: _rowIcon(Icons.business_outlined)),
    ];
    return AppCard(
      padding: EdgeInsets.zero,
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _CardTitle(Icons.location_on_outlined, 'Location',
              caption: 'Where sites see you, from your public IP'),
          for (var i = 0; i < rows.length; i++) ...[if (i > 0) _divider, rows[i]],
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

Widget _rowIcon(IconData icon) => SizedBox(width: 22, child: Icon(icon, size: 16, color: AppColors.text3));

/// "1", "2": a DNS server's place in the lookup order.
Widget _orderBadge(int n) => Container(
      width: 22,
      height: 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.line2),
      ),
      child: Text('$n', style: AppText.mono(11, FontWeight.w600, AppColors.text3)),
    );

class _DnsCard extends StatelessWidget {
  const _DnsCard({required this.net});
  final LocalNetworksResult? net;

  @override
  Widget build(BuildContext context) {
    final servers = net?.dns.where((e) => e.isNotEmpty).toList() ?? const <String>[];
    final String? empty;
    if (kIsWeb) {
      empty = 'Not available in the browser';
    } else if (Platform.isIOS) {
      empty = 'iOS doesn\'t share its DNS servers with apps';
    } else if (net == null) {
      empty = 'Reading…';
    } else if (servers.isEmpty) {
      empty = 'None found';
    } else {
      empty = null;
    }
    return AppCard(
      padding: EdgeInsets.zero,
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _CardTitle(Icons.dns_outlined, 'DNS servers', caption: 'Turn site names into addresses for this device'),
          if (empty != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(44, 0, 18, 14),
              child: Text(empty, style: AppText.ui(12, FontWeight.w400, AppColors.text3)),
            )
          else
            for (var i = 0; i < servers.length; i++) ...[
              if (i > 0) _divider,
              _DetailRow(
                title: i == 0 ? 'Primary' : (i == 1 ? 'Secondary' : 'Server ${i + 1}'),
                value: servers[i],
                copy: servers[i].replaceAll(' (Private DNS)', ''),
                mono: true,
                leading: _orderBadge(i + 1),
              ),
            ],
          if (empty == null) const SizedBox(height: 6),
        ],
      ),
    );
  }
}

class _LocalNetworkCard extends StatelessWidget {
  const _LocalNetworkCard({required this.net});
  final LocalNetworksResult? net;

  @override
  Widget build(BuildContext context) {
    final interfaces = net?.interfaces ?? const <NetworkInterface>[];
    return AppCard(
      padding: EdgeInsets.zero,
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _CardTitle(Icons.lan_outlined, 'Local network',
              caption: 'This device\'s address on each network, for sharing on the same network'),
          if (interfaces.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(44, 0, 18, 14),
              child: Text(kIsWeb ? 'Not available in the browser' : (net == null ? 'Reading…' : 'No network'),
                  style: AppText.ui(12, FontWeight.w400, AppColors.text3)),
            )
          else ...[
            for (var i = 0; i < interfaces.length; i++) ...[
              if (i > 0) _divider,
              _interfaceRow(interfaces[i]),
            ],
            const SizedBox(height: 6),
          ],
        ],
      ),
    );
  }

  /// "Wi-Fi (en0)" → "Wi-Fi" over "en0".
  static Widget _interfaceRow(NetworkInterface inf) {
    final m = RegExp(r'^(.*) \(([^)]+)\)$').firstMatch(inf.interfaceName);
    final name = m?.group(1) ?? inf.interfaceName;
    final device = m?.group(2);
    return _DetailRow(
      leading: IconTile(icon: _interfaceIcon(inf.interfaceName), size: 30, iconSize: 16, radius: 9),
      title: name,
      subtitle: device,
      value: inf.ipv4,
      copy: inf.ipv4,
      mono: true,
    );
  }

  static IconData _interfaceIcon(String label) {
    final l = label.toLowerCase();
    if (l.contains('vpn') || l.contains('tunnel') || l.contains('irnet')) return Icons.vpn_lock_outlined;
    if (l.contains('wi-fi') || l.contains('wifi') || l.contains('wlan') || l.contains('wireless')) return Icons.wifi;
    if (l.contains('mobile') || l.contains('cellular')) return Icons.signal_cellular_alt;
    if (l.contains('hotspot')) return Icons.wifi_tethering;
    if (l.contains('ethernet') || l.contains('lan') || l.contains('thunderbolt')) return Icons.settings_ethernet;
    return Icons.lan_outlined;
  }
}

/// Buttons that open the system's own network screens (adapters, proxy,
/// firewall…). Shown only where [shortcuts] has any: desktop builds.
class SystemShortcutsCard extends StatelessWidget {
  const SystemShortcutsCard({super.key, required this.shortcuts});
  final SystemShortcuts shortcuts;

  static IconData iconOf(SystemShortcut s) => switch (s) {
        SystemShortcut.networkConnections => Icons.settings_ethernet,
        SystemShortcut.networkSettings => Icons.lan_outlined,
        SystemShortcut.wifi => Icons.wifi,
        SystemShortcut.vpn => Icons.vpn_lock_outlined,
        SystemShortcut.proxy => Icons.swap_horiz,
        SystemShortcut.firewall => Icons.local_fire_department_outlined,
        SystemShortcut.internetOptions => Icons.public,
        SystemShortcut.deviceManager => Icons.developer_board_outlined,
        SystemShortcut.systemMonitor => Icons.monitor_heart_outlined,
      };

  Future<void> _open(BuildContext context, ShortcutEntry entry) async {
    if (await shortcuts.open(entry)) return;
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(
      content: Row(
        children: [
          const Icon(Icons.error_outline, size: 15, color: AppColors.warn),
          const SizedBox(width: 9),
          Flexible(
            child: Text('Couldn\'t open ${entry.label}', style: AppText.ui(12.5, FontWeight.w500, AppColors.text)),
          ),
        ],
      ),
      duration: const Duration(seconds: 3),
      backgroundColor: AppColors.card2,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: const BorderSide(color: AppColors.line2),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: EdgeInsets.zero,
      clip: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _CardTitle(Icons.tune, 'System network settings',
              caption: 'Open this computer\'s own network screens'),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final entry in shortcuts.entries)
                  AppButton(
                    label: entry.label,
                    icon: iconOf(entry.shortcut),
                    kind: AppButtonKind.outline,
                    height: 34,
                    onPressed: () => _open(context, entry),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Small info banner used on the mobile Connection screen.
class InfoNote extends StatelessWidget {
  const InfoNote(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: BoxDecoration(
        color: const Color(0x05FFFFFF),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: AppColors.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.info_outline, size: 15, color: AppColors.text3),
          const SizedBox(width: 9),
          Expanded(
            child: Text(text,
                style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.45)),
          ),
        ],
      ),
    );
  }
}
