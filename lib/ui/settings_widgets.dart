import 'package:flutter/material.dart';
import 'package:ir_net/data/shared_preferences.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/flag_tray_icon.dart';
import 'package:ir_net/utils/launch_at_login.dart';
import 'package:ir_net/utils/platform.dart';
import 'package:ir_net/utils/usage_collectors.dart';

import 'components.dart';
import 'quality_widgets.dart';
import 'theme.dart';

class SettingsView extends StatefulWidget {
  const SettingsView({super.key});

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _group('Behaviour', [
          _futureToggle(
            title: 'Auto-login to Kerio',
            subtitle: 'Reconnect to the balance account on launch',
            value: AppSharedPreferences.kerioAutoLogin,
            onChanged: AppSharedPreferences.setKerioAutoLogin,
          ),
          _futureToggle(
            title: 'Show leak detection on tray icon',
            subtitle: 'Reflect leak status in the system tray',
            value: AppSharedPreferences.showLeakInSysTray,
            onChanged: _trayIconSetting(AppSharedPreferences.setShowLeakInSysTray),
          ),
          if (FlagTrayIcon.isSupported)
            _futureToggle(
              title: 'Show country flag on tray icon',
              subtitle: 'Use the flag of the detected IP country as the tray icon',
              value: AppSharedPreferences.showCountryFlagInSysTray,
              onChanged:
                  _trayIconSetting(AppSharedPreferences.setShowCountryFlagInSysTray),
            ),
          if (PlatformUtils.isDesktop) _launchAtStartup(),
          _futureToggle(
            title: 'Check for updates',
            subtitle: 'Look for a newer IRNet on GitHub and show a banner when there is one',
            value: AppSharedPreferences.checkForUpdates,
            onChanged: bloc.setCheckForUpdates,
          ),
          if (PlatformUtils.isDesktop)
            _futureToggle(
              title: 'Stop on sleep',
              subtitle: 'Saves battery: disconnects the VPN and pauses IRNet\'s checks while the computer '
                  'sleeps, then reconnects and resumes when it wakes',
              value: AppSharedPreferences.stopOnSleep,
              onChanged: AppSharedPreferences.setStopOnSleep,
            ),
        ]),
        const SizedBox(height: 18),
        _group('Monitoring', [_leakCheckInterval()]),
        const SizedBox(height: 18),
        _group('Network quality', [
          _futureToggle(
            title: 'Quality monitoring',
            subtitle: 'Measure ping, jitter and packet loss in the background',
            value: AppSharedPreferences.qualityMonitoring,
            onChanged: bloc.quality.setEnabled,
          ),
          _probeInterval(),
          _clearRow(
            title: 'Clear quality history',
            subtitle: 'Deletes all measurements and server names',
            onConfirm: bloc.quality.clearHistory,
          ),
        ]),
        const SizedBox(height: 18),
        _group('Data usage', [
          if (usageUnsupportedReason() == null)
            _futureToggle(
              title: 'Track usage per app',
              subtitle: 'Attribute traffic to apps, domains and countries',
              value: AppSharedPreferences.usageTracking,
              onChanged: bloc.usage.setTracking,
            )
          else
            _SettingRow(
              title: 'Track usage per app',
              subtitle: usageUnsupportedReason()!,
              trailing: const AppSwitch(value: false, onChanged: null),
            ),
          _futureToggle(
            title: 'Look up destinations',
            subtitle: 'Country & owner from geojs.io (HTTPS), names via reverse DNS. VPN server addresses are never sent',
            value: AppSharedPreferences.usageLookups,
            onChanged: bloc.usage.setLookups,
          ),
          _clearRow(
            title: 'Clear usage history',
            subtitle: 'Deletes recorded traffic and looked-up addresses',
            onConfirm: bloc.usage.clearHistory,
          ),
        ]),
      ],
    );
  }

  Widget _leakCheckInterval() {
    return StreamBuilder<int>(
      stream: bloc.leakCheckInterval,
      builder: (context, snapshot) {
        return _SettingRow(
          title: 'Leak check interval',
          subtitle: 'How often your IP and the monitored sites are re-checked',
          trailing: SegmentedPills<int>(
            values: AppSharedPreferences.leakCheckIntervals,
            selected: snapshot.data ?? AppSharedPreferences.defaultLeakCheckInterval,
            label: (v) => '${v}s',
            onSelected: bloc.setLeakCheckInterval,
          ),
        );
      },
    );
  }

  Widget _probeInterval() {
    return FutureBuilder<int>(
      future: AppSharedPreferences.qualityInterval,
      builder: (context, snapshot) {
        final seconds = snapshot.data ?? 2;
        return _SettingRow(
          title: 'Probe interval',
          subtitle: 'Shorter catches more glitches · ≈ ${estimatedDailyMegabytes(seconds)} MB of data a day',
          trailing: SegmentedPills<int>(
            values: const [2, 5, 10],
            selected: seconds,
            label: (v) => '${v}s',
            onSelected: (v) async {
              await bloc.quality.setIntervalSeconds(v);
              if (mounted) setState(() {});
            },
          ),
        );
      },
    );
  }

  Widget _clearRow({
    required String title,
    required String subtitle,
    required Future<void> Function() onConfirm,
  }) {
    return _SettingRow(
      title: title,
      subtitle: subtitle,
      trailing: AppButton(
        label: 'Clear',
        kind: AppButtonKind.danger,
        height: 34,
        onPressed: () async {
          final ok = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              backgroundColor: AppColors.card,
              title: Text('$title?', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
              content: Text('This can\'t be undone.',
                  style: AppText.ui(13, FontWeight.w400, AppColors.text2)),
              actions: [
                TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: Text('Clear', style: AppText.ui(14, FontWeight.w600, AppColors.bad)),
                ),
              ],
            ),
          );
          if (ok == true) await onConfirm();
        },
      ),
    );
  }

  Widget _group(String title, List<Widget> rows) {
    final children = <Widget>[];
    for (var i = 0; i < rows.length; i++) {
      children.add(rows[i]);
      if (i != rows.length - 1) {
        children.add(Container(height: 1, color: AppColors.line));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Overline(title),
        const SizedBox(height: 10),
        AppCard(padding: EdgeInsets.zero, clip: true, child: Column(children: children)),
      ],
    );
  }

  /// Redraws the tray icon as soon as a setting that affects it is saved,
  /// instead of waiting for the next IP check.
  Future<void> Function(bool) _trayIconSetting(
      Future<void> Function(bool) save) {
    return (value) async {
      await save(value);
      bloc.onSysTrayIconSettingChanged();
    };
  }

  Widget _futureToggle({
    required String title,
    required String subtitle,
    required Future<bool> value,
    required Future<void> Function(bool) onChanged,
  }) {
    return FutureBuilder<bool>(
      future: value,
      builder: (context, snapshot) {
        final v = snapshot.data ?? false;
        return _SettingRow(
          title: title,
          subtitle: subtitle,
          trailing: AppSwitch(
            value: v,
            onChanged: (next) async {
              await onChanged(next);
              if (mounted) setState(() {});
            },
          ),
        );
      },
    );
  }

  Widget _launchAtStartup() {
    return FutureBuilder<LaunchAtLoginState>(
      future: LaunchAtLogin.state(),
      builder: (context, snapshot) {
        final state = snapshot.data;
        return _SettingRow(
          title: 'Launch on startup',
          subtitle: switch (state) {
            LaunchAtLoginState.needsApproval =>
              'Turned off in System Settings › General › Login Items: turn IRNet on there',
            LaunchAtLoginState.unsupported => 'Needs macOS 13 or later',
            _ => 'Start IRNet automatically when you log in',
          },
          trailing: AppSwitch(
            value: state == LaunchAtLoginState.on,
            onChanged: state == null || state == LaunchAtLoginState.unsupported
                ? null
                : (next) async {
                    // Opens Login Items when only the user can allow it.
                    await LaunchAtLogin.setEnabled(next);
                    if (mounted) setState(() {});
                  },
          ),
        );
      },
    );
  }
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.title,
    required this.subtitle,
    required this.trailing,
  });

  final String title;
  final String subtitle;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppText.ui(14, FontWeight.w500, AppColors.text)),
                const SizedBox(height: 3),
                Text(subtitle, style: AppText.ui(12, FontWeight.w400, AppColors.text3)),
              ],
            ),
          ),
          const SizedBox(width: 16),
          trailing,
        ],
      ),
    );
  }
}
