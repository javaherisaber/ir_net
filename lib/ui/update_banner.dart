import 'package:flutter/material.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/update_checker.dart';

import 'theme.dart';

/// "IRNet 1.7.0 is available": shown while GitHub has a newer release.
/// Where the release has an installer for this platform, "Install update"
/// downloads and starts it (with progress and a cancel), and "Release page"
/// stays as the fallback; elsewhere (iOS, web, no matching file) clicking
/// the banner opens the release page. The × hides it until the next one.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({
    super.key,
    this.compact = false,
    @visibleForTesting this.testInfo,
    @visibleForTesting this.testCanInstall,
    @visibleForTesting this.testInstall,
    @visibleForTesting this.onOpen,
    @visibleForTesting this.onDismiss,
    @visibleForTesting this.onInstall,
    @visibleForTesting this.onCancel,
  });

  final bool compact;
  final UpdateInfo? testInfo;
  final bool? testCanInstall;
  final UpdateInstallState? testInstall;
  final VoidCallback? onOpen;
  final VoidCallback? onDismiss;
  final VoidCallback? onInstall;
  final VoidCallback? onCancel;

  static const _ink = AppColors.onAccent;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<UpdateInfo?>(
      stream: testInfo == null ? bloc.update : Stream.value(testInfo),
      initialData: testInfo,
      builder: (context, snapshot) {
        final info = snapshot.data;
        if (info == null) return const SizedBox.shrink();
        final canInstall = testCanInstall ?? (testInfo == null && bloc.updateAssetFor(info) != null);
        if (!canInstall) return _banner(info, null);
        return StreamBuilder<UpdateInstallState>(
          stream: testInstall == null ? bloc.updateInstall : Stream.value(testInstall!),
          initialData: testInstall ?? UpdateInstallState.idle,
          builder: (context, install) => _banner(info, install.data ?? UpdateInstallState.idle),
        );
      },
    );
  }

  /// [install] is null where IRNet can't install this release itself.
  Widget _banner(UpdateInfo info, UpdateInstallState? install) {
    const ink = _ink;
    return Material(
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: Ink(
        decoration: const BoxDecoration(gradient: AppGradients.brand),
        child: InkWell(
          onTap: install == null ? (onOpen ?? bloc.openUpdate) : null,
          child: Padding(
            padding: EdgeInsets.fromLTRB(compact ? 14 : 12, 11, 2, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: ink.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: const Icon(Icons.system_update_alt, size: 17, color: ink),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Update available', style: AppText.ui(13, FontWeight.w700, ink)),
                      const SizedBox(height: 2),
                      Text('IRNet ${info.version} is out.',
                          style: AppText.ui(11.5, FontWeight.w500, ink.withValues(alpha: 0.85))),
                      const SizedBox(height: 6),
                      if (install == null)
                        _link('Download on GitHub', null)
                      else
                        ..._install(install),
                    ],
                  ),
                ),
                if (install?.stage != UpdateStage.downloading && install?.stage != UpdateStage.installing)
                  Tooltip(
                    message: 'Hide until the next version',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: onDismiss ?? bloc.dismissUpdate,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(Icons.close, size: 15, color: ink.withValues(alpha: 0.7)),
                      ),
                    ),
                  )
                else
                  const SizedBox(width: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _install(UpdateInstallState install) {
    final note = install.message;
    switch (install.stage) {
      case UpdateStage.downloading:
        final progress = install.progress;
        return [
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              color: _ink,
              backgroundColor: _ink.withValues(alpha: 0.15),
            ),
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              Expanded(
                child: Text(
                  progress == null
                      ? 'Downloading ${_megabytes(install.received)}'
                      : 'Downloading ${(progress * 100).floor()}%',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _note,
                ),
              ),
              _link('Cancel', onCancel ?? bloc.cancelUpdateInstall, chevron: false),
            ],
          ),
        ];
      case UpdateStage.installing:
        return [Text(note ?? 'Starting the installer…', style: _note)];
      case UpdateStage.done:
      case UpdateStage.idle:
      case UpdateStage.failed:
        // Once open, the installer (or disk image) can be closed by mistake:
        // "Open again" starts the downloaded file again without downloading.
        final label = switch (install.stage) {
          UpdateStage.failed => 'Try again',
          UpdateStage.done => 'Open again',
          _ => 'Install update',
        };
        return [
          if (note != null) ...[Text(note, style: _note), const SizedBox(height: 6)],
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _button(label, onInstall ?? bloc.installUpdate),
              _link('Release page', onOpen ?? bloc.openUpdate),
            ],
          ),
        ];
    }
  }

  static final _note = AppText.ui(11.5, FontWeight.w500, _ink.withValues(alpha: 0.85));

  static String _megabytes(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  Widget _button(String label, VoidCallback onTap) {
    return Material(
      color: _ink.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.download, size: 14, color: _ink),
              const SizedBox(width: 4),
              Text(label, style: AppText.ui(11.5, FontWeight.w700, _ink)),
            ],
          ),
        ),
      ),
    );
  }

  /// A text link; with no [onTap] it's only a label (the banner opens).
  Widget _link(String label, VoidCallback? onTap, {bool chevron = true}) {
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(label,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: AppText.ui(11.5, FontWeight.w700, _ink)),
        ),
        if (chevron) const Icon(Icons.chevron_right, size: 16, color: _ink),
      ],
    );
    if (onTap == null) return row;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: row),
    );
  }
}
