import 'package:flutter/material.dart';
import 'package:ir_net/call_devices_bloc.dart';
import 'package:ir_net/data/call_devices.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/device_camera.dart';
import 'package:ir_net/utils/platform.dart';

import 'components.dart';
import 'quality_widgets.dart';
import 'theme.dart';

IconData deviceIcon(DeviceKind kind) => switch (kind) {
      DeviceKind.microphone => Icons.mic_none_rounded,
      DeviceKind.speaker => Icons.volume_up_outlined,
      DeviceKind.camera => Icons.videocam_outlined,
    };

/// The microphone, speaker and camera check: a camera preview, the
/// microphone's live level, a test sound, record-and-play-back and the
/// speaker → microphone delay, each with a device picker. The devices are
/// open only while this card is on screen (and the app is in front).
class DeviceCheckCard extends StatefulWidget {
  const DeviceCheckCard({super.key, this.compact = false, this.devices});
  final bool compact;

  /// The check to show; the app's own by default (tests pass a fake).
  final CallDevicesBloc? devices;

  @override
  State<DeviceCheckCard> createState() => _DeviceCheckCardState();
}

class _DeviceCheckCardState extends State<DeviceCheckCard> {
  late final CallDevicesBloc _devices = widget.devices ?? bloc.devices;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _devices.attach();
    // A hidden window or a phone app in the background lets go of the
    // microphone and camera.
    _lifecycle = AppLifecycleListener(onHide: _devices.pause, onShow: _devices.resume);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _devices.detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<DeviceCheckState>(
      stream: _devices.state,
      initialData: _devices.value,
      builder: (context, snapshot) => _card(snapshot.data ?? const DeviceCheckState()),
    );
  }

  Widget _card(DeviceCheckState state) {
    final compact = widget.compact;
    return AppCard(
      padding: EdgeInsets.all(compact ? 16 : 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.headset_mic_outlined, size: 16, color: AppColors.accent),
              const SizedBox(width: 9),
              Expanded(
                child: Text('YOUR DEVICES', style: AppText.ui(12, FontWeight.w600, AppColors.text2, letterSpacing: 0.6)),
              ),
              _SummaryPill(state),
            ],
          ),
          const SizedBox(height: 14),
          if (state.notice != null) ...[
            InfoBanner(
              state.notice!,
              icon: Icons.usb_off_outlined,
              action: IconActionButton(icon: Icons.close, size: 28, onPressed: _devices.dismissNotice),
            ),
            const SizedBox(height: 12),
          ],
          LayoutBuilder(builder: (context, c) {
            final camera = _CameraPanel(state: state, devices: _devices, compact: compact);
            final audio = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _MicPanel(state: state, devices: _devices),
                const SizedBox(height: 12),
                _SpeakerPanel(state: state, devices: _devices),
              ],
            );
            if (c.maxWidth < 720) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [camera, const SizedBox(height: 12), audio],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 11, child: camera),
                const SizedBox(width: 14),
                Expanded(flex: 10, child: audio),
              ],
            );
          }),
          const SizedBox(height: 12),
          _DelayPanel(state: state, devices: _devices),
          const SizedBox(height: 12),
          Text(
            'Nothing is recorded or sent anywhere. The microphone and camera stay open only while this '
            'section is on screen.',
            style: AppText.ui(10.5, FontWeight.w400, AppColors.text3, height: 1.45),
          ),
        ],
      ),
    );
  }
}

/// "Checking", "Ready" or how many devices need a look.
class _SummaryPill extends StatelessWidget {
  const _SummaryPill(this.state);
  final DeviceCheckState state;

  @override
  Widget build(BuildContext context) {
    final checks = [
      state.mic.status,
      state.speakerCheck.status,
      if (state.cameraOn) state.cameraCheck.status,
    ];
    if (!state.loaded || checks.contains(DeviceStatus.starting)) {
      return const Pill(label: 'Checking', textColor: AppColors.accent, background: AppColors.accentSoft);
    }
    final muted = state.speakerCheck.status == DeviceStatus.on && (state.output?.silent ?? false);
    final issues = checks.where((s) => s != DeviceStatus.on && s != DeviceStatus.off).length + (muted ? 1 : 0);
    if (issues == 0) {
      return const Pill(label: 'Ready', dotColor: AppColors.good, textColor: AppColors.good, background: AppColors.goodSoft);
    }
    return Pill(
      label: issues == 1 ? '1 needs a look' : '$issues need a look',
      dotColor: AppColors.warn,
      textColor: AppColors.warn,
      background: AppColors.warnSoft,
    );
  }
}

// ───────────────────────────── shared bits ─────────────────────────────

/// A rounded inner panel with a caption, a status pill and content.
class _Panel extends StatelessWidget {
  const _Panel({required this.icon, required this.title, required this.children, this.status});
  final IconData icon;
  final String title;
  final Widget? status;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: BoxDecoration(
        color: const Color(0x08FFFFFF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: AppColors.text3),
              const SizedBox(width: 7),
              Expanded(child: Overline(title)),
              if (status != null) status!,
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill(this.status, {this.onLabel = 'Working', this.onColor = AppColors.good});
  final DeviceStatus status;
  final String onLabel;
  final Color onColor;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (status) {
      DeviceStatus.on => (onLabel, onColor),
      DeviceStatus.starting => ('Starting', AppColors.accent),
      DeviceStatus.blocked => ('Blocked', AppColors.bad),
      DeviceStatus.failed => ('Not working', AppColors.bad),
      DeviceStatus.unavailable => ('Unavailable', AppColors.text3),
      DeviceStatus.off => ('Off', AppColors.text3),
    };
    return Pill(
      label: label,
      dotColor: status == DeviceStatus.starting ? null : color,
      textColor: color,
      background: color == AppColors.text3 ? AppColors.card2 : color.withValues(alpha: 0.12),
    );
  }
}

/// The chosen device as a pill; opens the list of every device of its kind.
class _DevicePicker extends StatelessWidget {
  const _DevicePicker({required this.kind, required this.state, required this.onSelected});
  final DeviceKind kind;
  final DeviceCheckState state;
  final ValueChanged<MediaDevice> onSelected;

  @override
  Widget build(BuildContext context) {
    final devices = state.devicesOf(kind);
    final selected = state.selectedOf(kind);
    final label = selected?.name ??
        (!state.loaded ? 'Looking for devices…' : 'No ${kind.label.toLowerCase()} found');
    final pill = Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: AppColors.card2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.line2),
      ),
      child: Row(
        children: [
          Icon(deviceIcon(kind), size: 15, color: AppColors.text2),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.ui(12.5, FontWeight.w600, selected == null ? AppColors.text3 : AppColors.text)),
          ),
          if (devices.length > 1) ...[
            const SizedBox(width: 6),
            Text('${devices.length}', style: AppText.mono(11, FontWeight.w600, AppColors.text3)),
          ],
          const SizedBox(width: 4),
          const Icon(Icons.expand_more, size: 17, color: AppColors.text3),
        ],
      ),
    );
    return PopupMenuButton<MediaDevice>(
      tooltip: 'Choose a ${kind.label.toLowerCase()}',
      enabled: devices.isNotEmpty,
      color: AppColors.card2,
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 240, maxWidth: 420),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12), side: const BorderSide(color: AppColors.line2)),
      onSelected: onSelected,
      itemBuilder: (_) => [
        for (final d in devices)
          PopupMenuItem(
            value: d,
            child: Row(
              children: [
                SizedBox(
                  width: 22,
                  child: d == selected ? const Icon(Icons.check, size: 16, color: AppColors.accent) : null,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(d.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppText.ui(13, FontWeight.w500, AppColors.text)),
                      if (d.detail != null || d.isDefault)
                        Text(
                          [if (d.detail != null) d.detail!, if (d.isDefault && d.id != MediaDevice.systemRoute) 'System default']
                              .join(' · '),
                          style: AppText.ui(11, FontWeight.w400, AppColors.text3),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
      child: pill,
    );
  }
}

/// Why a device can't be used, with what can be done about it.
class _Problem extends StatelessWidget {
  const _Problem({required this.kind, required this.check, required this.devices});
  final DeviceKind kind;
  final DeviceCheck check;
  final CallDevicesBloc devices;

  @override
  Widget build(BuildContext context) {
    final blocked = check.status == DeviceStatus.blocked;
    final where = PlatformUtils.isMobile ? 'IRNet\'s settings' : 'privacy settings';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          check.error ?? (blocked ? 'IRNet isn\'t allowed to use it' : 'It isn\'t working'),
          style: AppText.ui(11.5, FontWeight.w500, blocked ? AppColors.bad : AppColors.text2, height: 1.4),
        ),
        if (blocked || check.status == DeviceStatus.failed) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (blocked)
                AppButton(
                  label: 'Open $where',
                  icon: Icons.open_in_new,
                  kind: AppButtonKind.outline,
                  height: 32,
                  onPressed: () => devices.openPrivacySettings(kind),
                ),
              AppButton(
                label: 'Try again',
                icon: Icons.refresh,
                kind: AppButtonKind.ghostAccent,
                height: 32,
                onPressed: () => devices.retry(kind),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// A level meter of [segments] bars: green, then amber near full scale.
class LevelMeter extends StatelessWidget {
  const LevelMeter({super.key, required this.level, this.segments = 28, this.color = AppColors.good, this.clipping = false});

  /// 0–1.
  final double level;
  final int segments;
  final Color color;
  final bool clipping;

  @override
  Widget build(BuildContext context) {
    final lit = (level.clamp(0.0, 1.0) * segments).round();
    return SizedBox(
      height: 10,
      child: Row(
        children: [
          for (var i = 0; i < segments; i++) ...[
            if (i > 0) const SizedBox(width: 2),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: i >= lit
                      ? AppColors.grid
                      : clipping && i >= segments * 0.85
                          ? AppColors.bad
                          : i >= segments * 0.85
                              ? AppColors.warn
                              : color,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ───────────────────────────── camera ─────────────────────────────

class _CameraPanel extends StatelessWidget {
  const _CameraPanel({required this.state, required this.devices, required this.compact});
  final DeviceCheckState state;
  final CallDevicesBloc devices;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final check = state.cameraCheck;
    final session = check.session;
    // Phones held upright get an upright preview.
    final portrait = PlatformUtils.isMobile && MediaQuery.orientationOf(context) == Orientation.portrait;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: AspectRatio(
            aspectRatio: portrait ? 4 / 5 : 16 / 9,
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF070A0E),
                border: Border.all(color: AppColors.line),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Stack(
                children: [
                  Positioned.fill(child: _content(check, session, portrait)),
                  if (session != null && check.status == DeviceStatus.on)
                    Positioned(left: 10, top: 10, right: 10, child: _CameraStats(session)),
                  Positioned(
                    right: 10,
                    bottom: 10,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (session != null && check.status == DeviceStatus.on) ...[
                          _RoundButton(
                            icon: Icons.flip,
                            tooltip: state.mirrored ? 'Show as others see it' : 'Mirror, like a mirror',
                            active: state.mirrored,
                            onPressed: () => devices.setMirrored(!state.mirrored),
                          ),
                          const SizedBox(width: 8),
                        ],
                        if (state.cameras.isNotEmpty)
                          _RoundButton(
                            icon: state.cameraOn ? Icons.videocam_outlined : Icons.videocam_off_outlined,
                            tooltip: state.cameraOn ? 'Turn the camera off' : 'Turn the camera on',
                            danger: !state.cameraOn,
                            onPressed: () => devices.setCameraOn(!state.cameraOn),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _DevicePicker(kind: DeviceKind.camera, state: state, onSelected: devices.selectCamera),
      ],
    );
  }

  Widget _content(CameraCheck check, CameraSession? session, bool portrait) {
    if (session != null && check.status == DeviceStatus.on) {
      // The frames fill the box; a call shows them cropped the same way.
      final ratio = portrait && session.aspectRatio > 1 ? 1 / session.aspectRatio : session.aspectRatio;
      return FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: 1000 * ratio,
          height: 1000,
          child: Transform.flip(flipX: state.mirrored, child: session.preview()),
        ),
      );
    }
    if (!state.cameraOn) {
      return _CameraMessage(
        icon: Icons.videocam_off_outlined,
        text: 'The camera is off',
        action: state.cameras.isEmpty
            ? null
            : AppButton(
                label: 'Turn on',
                icon: Icons.videocam_outlined,
                kind: AppButtonKind.ghostAccent,
                height: 32,
                onPressed: () => devices.setCameraOn(true),
              ),
      );
    }
    switch (check.status) {
      case DeviceStatus.starting:
      case DeviceStatus.off:
        return const Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.text3),
          ),
        );
      case DeviceStatus.blocked:
      case DeviceStatus.failed:
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(check.status == DeviceStatus.blocked ? Icons.lock_outline : Icons.no_photography_outlined,
                    size: 26, color: AppColors.text3),
                const SizedBox(height: 10),
                _Problem(kind: DeviceKind.camera, check: check, devices: devices),
              ],
            ),
          ),
        );
      case DeviceStatus.unavailable:
      case DeviceStatus.on:
        return _CameraMessage(icon: Icons.no_photography_outlined, text: check.error ?? 'No camera');
    }
  }
}

class _CameraMessage extends StatelessWidget {
  const _CameraMessage({required this.icon, required this.text, this.action});
  final IconData icon;
  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 26, color: AppColors.text3),
            const SizedBox(height: 8),
            Text(text, textAlign: TextAlign.center, style: AppText.ui(12, FontWeight.w500, AppColors.text2)),
            if (action != null) ...[const SizedBox(height: 10), action!],
          ],
        ),
      ),
    );
  }
}

/// Resolution, frame rate and delay, over the preview.
class _CameraStats extends StatelessWidget {
  const _CameraStats(this.session);
  final CameraSession session;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CameraStats>(
      valueListenable: session.stats,
      builder: (context, stats, _) {
        final fps = stats.fps;
        return Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (stats.width != null && stats.height != null) _chip('${stats.width}×${stats.height}'),
            if (fps != null) _chip('${fps.round()} fps', warn: fps < 15),
            if (stats.delayMs != null) _chip('${stats.delayMs!.round()} ms delay', warn: stats.delayMs! > 150),
            if (session.startup > Duration.zero) _chip('opened in ${(session.startup.inMilliseconds / 1000).toStringAsFixed(1)} s'),
          ],
        );
      },
    );
  }

  Widget _chip(String text, {bool warn = false}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: const Color(0xA6000000), borderRadius: BorderRadius.circular(7)),
        child: Text(text, style: AppText.mono(10.5, FontWeight.w600, warn ? AppColors.warn : AppColors.text)),
      );
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.active = false,
    this.danger = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final fg = danger ? AppColors.bad : (active ? AppColors.accent : AppColors.text);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: danger ? const Color(0xCC2A1214) : const Color(0xA6000000),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox(width: 34, height: 34, child: Icon(icon, size: 17, color: fg)),
        ),
      ),
    );
  }
}

// ───────────────────────────── microphone ─────────────────────────────

class _MicPanel extends StatelessWidget {
  const _MicPanel({required this.state, required this.devices});
  final DeviceCheckState state;
  final CallDevicesBloc devices;

  @override
  Widget build(BuildContext context) {
    final check = state.mic;
    final on = check.status == DeviceStatus.on;
    return StreamBuilder<MicReading>(
      stream: devices.micLevel,
      initialData: devices.micValue,
      builder: (context, snapshot) {
        final reading = snapshot.data ?? MicReading.quiet;
        return _Panel(
          icon: Icons.mic_none_rounded,
          title: 'Microphone',
          status: on && reading.silent
              ? const _StatusPill(DeviceStatus.on, onLabel: 'Silent', onColor: AppColors.warn)
              : _StatusPill(check.status, onLabel: reading.hearing ? 'Hearing you' : 'Working'),
          children: [
            _DevicePicker(kind: DeviceKind.microphone, state: state, onSelected: devices.selectMicrophone),
            const SizedBox(height: 12),
            if (on || check.status == DeviceStatus.starting) ...[
              LevelMeter(level: on ? reading.meter : 0, clipping: reading.clipping),
              const SizedBox(height: 8),
              _micLine(reading, on),
              const SizedBox(height: 12),
              _playback(on),
            ] else
              _Problem(kind: DeviceKind.microphone, check: check, devices: devices),
          ],
        );
      },
    );
  }

  Widget _micLine(MicReading r, bool on) {
    final (text, color) = !on
        ? ('Opening the microphone…', AppColors.text3)
        : r.silent
            ? ('Only digital silence: the microphone is muted (a mute key or switch), or another app holds it.',
                AppColors.warn)
            : r.clipping
                ? ('Too loud: your voice distorts. Turn the input volume down or move back a little.', AppColors.warn)
                : r.hearing
                    ? ('Hearing you · ${r.levelDb.round()} dB', AppColors.good)
                    : ('Say something to test it${_noise(r)}', AppColors.text3);
    return Text(text, style: AppText.ui(11.5, FontWeight.w500, color, height: 1.4));
  }

  static String _noise(MicReading r) {
    final noise = r.noiseDb;
    if (noise == null) return '';
    final label = noise > -35
        ? 'noisy'
        : noise > -50
            ? 'some background noise'
            : 'quiet room';
    return ' · $label (${noise.round()} dB)';
  }

  Widget _playback(bool on) {
    final running = state.running == SoundCheck.playback;
    final label = !running
        ? 'Record and play back'
        : state.playback == PlaybackPhase.recording
            ? 'Recording… speak now'
            : 'Playing it back…';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            AppButton(
              label: label,
              icon: running
                  ? (state.playback == PlaybackPhase.recording ? Icons.fiber_manual_record : Icons.play_arrow)
                  : Icons.replay,
              kind: AppButtonKind.ghostAccent,
              height: 32,
              onPressed: on && state.running == null ? devices.recordAndPlayBack : null,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                running ? '' : 'Hear yourself as others in a call will',
                maxLines: 2,
                style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.35),
              ),
            ),
          ],
        ),
        if (running) ...[
          const SizedBox(height: 10),
          TrackBar(fraction: state.progress, height: 4),
        ],
      ],
    );
  }
}

// ───────────────────────────── speaker ─────────────────────────────

class _SpeakerPanel extends StatelessWidget {
  const _SpeakerPanel({required this.state, required this.devices});
  final DeviceCheckState state;
  final CallDevicesBloc devices;

  @override
  Widget build(BuildContext context) {
    final check = state.speakerCheck;
    final on = check.status == DeviceStatus.on;
    final heard = state.heard;
    final output = on ? state.output : null;
    return _Panel(
      icon: Icons.volume_up_outlined,
      title: 'Speaker',
      status: heard == false
          ? const _StatusPill(DeviceStatus.on, onLabel: 'Not heard', onColor: AppColors.warn)
          : output != null && output.silent
              ? _StatusPill(DeviceStatus.on, onLabel: output.muted ? 'Muted' : 'Volume off', onColor: AppColors.warn)
              : _StatusPill(check.status,
                  onLabel: heard == true ? 'Working' : 'Ready', onColor: heard == true ? AppColors.good : AppColors.accent),
      children: [
        _DevicePicker(kind: DeviceKind.speaker, state: state, onSelected: devices.selectSpeaker),
        const SizedBox(height: 12),
        if (on || check.status == DeviceStatus.starting) ...[
          StreamBuilder<double>(
            stream: devices.speakerLevel,
            initialData: 0,
            builder: (context, snapshot) => LevelMeter(level: snapshot.data ?? 0, color: AppColors.accent),
          ),
          const SizedBox(height: 12),
          _testRow(on),
        ] else
          _Problem(kind: DeviceKind.speaker, check: check, devices: devices),
      ],
    );
  }

  Widget _testRow(bool on) {
    final playing = state.running == SoundCheck.testSound;
    final Widget answer;
    if (state.askHeard) {
      answer = Row(
        children: [
          Flexible(child: Text('Did you hear the chime?', style: AppText.ui(11.5, FontWeight.w500, AppColors.text2))),
          const SizedBox(width: 8),
          AppButton(label: 'Yes', kind: AppButtonKind.outline, height: 30, onPressed: () => devices.answerHeard(true)),
          const SizedBox(width: 6),
          AppButton(label: 'No', kind: AppButtonKind.outline, height: 30, onPressed: () => devices.answerHeard(false)),
        ],
      );
    } else if (state.heard == false) {
      answer = Text(
        'Check the volume and the mute key, and that this is the speaker you listen on. Try another one above.',
        style: AppText.ui(11, FontWeight.w500, AppColors.warn, height: 1.4),
      );
    } else if (state.heard == true) {
      answer = Text('The speaker works', style: AppText.ui(11.5, FontWeight.w500, AppColors.good));
    } else if (_volumeNote() case final note?) {
      answer = Text(note, style: AppText.ui(11, FontWeight.w500, AppColors.warn, height: 1.35));
    } else {
      answer = Text('A short chime at a normal volume',
          style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.35));
    }
    return Row(
      children: [
        AppButton(
          label: playing ? 'Playing…' : 'Play test sound',
          icon: Icons.music_note_outlined,
          kind: AppButtonKind.ghostAccent,
          height: 32,
          onPressed: on && state.running == null ? devices.playTestSound : null,
        ),
        const SizedBox(width: 10),
        Expanded(child: answer),
      ],
    );
  }

  /// Why the chime may not be heard: the system's own volume.
  String? _volumeNote() {
    final output = state.output;
    if (output == null) return null;
    if (output.muted) return 'The sound is muted: turn it on to hear the chime';
    if (output.silent) return 'The volume is all the way down: turn it up to hear the chime';
    if (output.low) return 'The volume is at ${(output.volume! * 100).round()}%: turn it up to hear the chime';
    return null;
  }
}

// ───────────────────────────── delay ─────────────────────────────

class _DelayPanel extends StatelessWidget {
  const _DelayPanel({required this.state, required this.devices});
  final DeviceCheckState state;
  final CallDevicesBloc devices;

  @override
  Widget build(BuildContext context) {
    final result = state.delay;
    final running = state.running == SoundCheck.delay;
    final ready = state.mic.status == DeviceStatus.on && state.speakerCheck.status == DeviceStatus.on;
    final grade = result?.grade;
    final Widget? pill = grade == null
        ? (result != null && !result.heard
            ? const Pill(label: 'Not heard', dotColor: AppColors.warn, textColor: AppColors.warn, background: AppColors.warnSoft)
            : null)
        : Pill(
            label: grade.label,
            dotColor: _gradeColor(grade),
            textColor: _gradeColor(grade),
            background: _gradeColor(grade).withValues(alpha: 0.12),
          );
    return _Panel(
      icon: Icons.timer_outlined,
      title: 'Speaker → microphone delay',
      status: pill,
      children: [
        LayoutBuilder(builder: (context, c) {
          final value = _value(result);
          final button = AppButton(
            label: running ? 'Listening…' : (result == null ? 'Measure delay' : 'Measure again'),
            icon: running ? null : Icons.graphic_eq,
            kind: AppButtonKind.ghostAccent,
            height: 34,
            onPressed: ready && state.running == null ? devices.measureDelay : null,
          );
          if (c.maxWidth < 460) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [value, const SizedBox(height: 10), button],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [Expanded(child: value), const SizedBox(width: 12), button],
          );
        }),
        if (running) ...[
          const SizedBox(height: 10),
          TrackBar(fraction: state.progress, height: 4),
          const SizedBox(height: 6),
          Text('Playing four short chirps: keep the room quiet for a few seconds.',
              style: AppText.ui(11, FontWeight.w500, AppColors.text2)),
        ],
        if (state.delayError != null) ...[
          const SizedBox(height: 8),
          Text(state.delayError!, style: AppText.ui(11.5, FontWeight.w500, AppColors.bad)),
        ],
        const SizedBox(height: 10),
        Text(
          'The delay the speaker and microphone add to every call, on top of the network\'s: chirps go out of '
          'the speaker and are timed back into the microphone. Under 150 ms is good; Bluetooth often adds '
          '150–300 ms. Speakers also let the microphone hear the other side, which call apps must cancel: '
          'headphones avoid both.',
          style: AppText.ui(10.5, FontWeight.w400, AppColors.text3, height: 1.45),
        ),
      ],
    );
  }

  Widget _value(AudioDelayResult? result) {
    if (result == null) {
      return Text(
        state.mic.status == DeviceStatus.on && state.speakerCheck.status == DeviceStatus.on
            ? 'Not measured yet'
            : 'Needs a working microphone and speaker',
        style: AppText.ui(12, FontWeight.w500, AppColors.text3),
      );
    }
    final delay = result.delayMs;
    if (delay == null) {
      return Text(
        state.output?.silent ?? false
            ? 'The microphone didn\'t hear the speaker: its sound is off. Turn it on and measure again.'
            : 'The microphone didn\'t hear the speaker. That\'s expected with headphones; on speakers, turn the '
                'volume up and measure again.',
        style: AppText.ui(11.5, FontWeight.w500, AppColors.warn, height: 1.4),
      );
    }
    final spread = result.spreadMs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text('${delay.round()}', style: AppText.ui(28, FontWeight.w700, AppColors.text, height: 1)),
            const SizedBox(width: 5),
            Text('ms', style: AppText.ui(12, FontWeight.w500, AppColors.text3)),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          [
            'heard ${result.delaysMs.length} of ${result.probes} chirps',
            if (spread != null) '±${(spread / 2).toStringAsFixed(spread < 2 ? 1 : 0)} ms',
            if (result.speaker != null && result.microphone != null) '${result.speaker} → ${result.microphone}',
          ].join(' · '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.35),
        ),
      ],
    );
  }

  static Color _gradeColor(DelayGrade grade) => switch (grade) {
        DelayGrade.good => AppColors.good,
        DelayGrade.fair => AppColors.warn,
        DelayGrade.poor => AppColors.bad,
      };
}
