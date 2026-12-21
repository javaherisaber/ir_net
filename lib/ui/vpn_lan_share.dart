part of 'vpn_widgets.dart';

// ───────────────────────────── VPN sharing ─────────────────────────────

/// Lays the sharing screens out as on an Android phone (hotspot wording,
/// camera scanning), or not: for tests, which can't run as one.
@visibleForTesting
bool? debugShareAsPhone;

bool get _isAndroid => debugShareAsPhone ?? (!kIsWeb && Platform.isAndroid);

/// What to call this device in the sharing texts.
String get _self => _isAndroid ? 'phone' : 'computer';

/// The VPN section's "Share" tab: this device's share, and joining another's.
class VpnShareView extends StatelessWidget {
  const VpnShareView({super.key, required this.state, this.compact = false});
  final V2rayState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final share = bloc.v2ray.share;
    return ListenableBuilder(
      listenable: share,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ShareHostCard(share: share, state: state, compact: compact),
          const SizedBox(height: 12),
          _JoinShareCard(state: state, compact: compact),
        ],
      ),
    );
  }
}

/// An icon, a title with a line under it, and something on the right.
class _ShareCardHeader extends StatelessWidget {
  const _ShareCardHeader({required this.icon, required this.title, required this.subtitle, this.trailing});
  final IconData icon;
  final String title;
  final String subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        IconTile(icon: icon, size: 38, iconSize: 20, radius: 11),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: AppText.ui(15, FontWeight.w700, AppColors.text)),
              const SizedBox(height: 3),
              Text(subtitle, style: AppText.ui(12, FontWeight.w400, AppColors.text3, height: 1.4)),
            ],
          ),
        ),
        if (trailing != null) ...[const SizedBox(width: 12), trailing!],
      ],
    );
  }
}

class _ShareHostCard extends StatelessWidget {
  const _ShareHostCard({required this.share, required this.state, required this.compact});
  final ShareController share;
  final V2rayState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final devices = share.devices;
    return AppCard(
      padding: EdgeInsets.all(compact ? 16 : 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ShareCardHeader(
            icon: Icons.wifi_tethering,
            title: 'Share this VPN',
            subtitle: _isAndroid
                ? 'Let your other devices go online through this phone\'s VPN, over its hotspot or the same Wi-Fi. '
                    'No root needed.'
                : 'Let your other devices go online through this computer\'s VPN, over the same Wi-Fi or network.',
            trailing: share.busy
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                : AppSwitch(value: share.enabled, onChanged: share.loaded ? share.setEnabled : null),
          ),
          if (share.enabled) ...[
            const SizedBox(height: 16),
            _ShareStatusBanner(share: share, state: state),
            if (share.hotspotWentOff) ...[
              const SizedBox(height: 10),
              _StatusBox(
                icon: Icons.wifi_tethering_off,
                color: AppColors.warn,
                title: 'This phone\'s hotspot turned off',
                detail: 'Android can do that when no device has used it for a while. Turn it on again, then scan its '
                    'new code with the other device.',
                action: AppButton(
                  label: 'Turn it on',
                  icon: Icons.wifi_tethering,
                  kind: AppButtonKind.ghostAccent,
                  height: 32,
                  // The window turns it on, and shows the new code.
                  onPressed: () => _addDevice(context),
                ),
              ),
            ],
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(child: Overline(devices.isEmpty ? 'Devices' : 'Devices · ${devices.length}')),
                AppButton(
                  label: 'Add a device',
                  icon: Icons.add,
                  height: 34,
                  onPressed: () => _addDevice(context),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (devices.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text('None yet. Add one, then scan its QR code from that device.',
                    style: AppText.ui(12, FontWeight.w400, AppColors.text3, height: 1.4)),
              )
            else
              for (final d in devices) _SharedDeviceRow(device: d, onRemove: () => _confirmRemove(context, d)),
            const SizedBox(height: 22),
            // The user's own wording (2026-12-08): keep it as it is.
            Text('When a VPN is turned off here', style: AppText.ui(13.5, FontWeight.w700, AppColors.text)),
            const SizedBox(height: 10),
            _RouteOption(
              selected: share.route == ShareRoute.irnet,
              title: 'Other devices cut off from the internet (kill-switch)',
              onTap: share.busy ? null : () => share.setRoute(ShareRoute.irnet),
            ),
            const SizedBox(height: 8),
            _RouteOption(
              selected: share.route == ShareRoute.device,
              title: 'Other devices stay online as a regular hotspot',
              onTap: share.busy ? null : () => share.setRoute(ShareRoute.device),
            ),
            const SizedBox(height: 14),
            _ShareTips(share: share),
          ],
        ],
      ),
    );
  }

  void _addDevice(BuildContext context) =>
      showDialog<void>(context: context, builder: (_) => _AddDeviceDialog(share: share));

  Future<void> _confirmRemove(BuildContext context, SharedDevice d) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.card,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16), side: const BorderSide(color: AppColors.line2)),
        title: Text('Remove ${d.name}?', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
        content: Text('It can\'t use this VPN any more until it\'s added again.',
            style: AppText.ui(13, FontWeight.w400, AppColors.text2)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          AppButton(
              label: 'Remove', kind: AppButtonKind.danger, height: 36, onPressed: () => Navigator.pop(context, true)),
        ],
      ),
    );
    if (ok == true) await share.removeDevice(d.publicKey);
  }
}

/// What sharing is doing right now, in one coloured box.
class _ShareStatusBanner extends StatelessWidget {
  const _ShareStatusBanner({required this.share, required this.state});
  final ShareController share;
  final V2rayState state;

  @override
  Widget build(BuildContext context) {
    final error = share.error;
    final st = share.status;
    final n = share.devices.length;
    final vpn = state.connection;
    // Offered while IRNet's VPN is off and nothing is bringing it up.
    final connect = vpn.isOn || state.profiles.isEmpty
        ? null
        : AppButton(
            label: 'Connect the VPN',
            icon: Icons.power_settings_new,
            kind: AppButtonKind.ghostAccent,
            height: 32,
            onPressed: bloc.v2ray.connect,
          );
    final IconData? icon;
    final Color color;
    final String title;
    final String? detail;
    Widget? action;
    if (error != null) {
      icon = Icons.error_outline;
      color = AppColors.bad;
      title = 'Sharing isn\'t working';
      detail = error;
    } else if (!st.running) {
      // (While it changes over or stops, the switch spins and this keeps
      // saying what's running.)
      icon = null;
      color = AppColors.text2;
      title = 'Starting…';
      detail = null;
    } else if (st.vpnOn) {
      icon = Icons.check_circle;
      color = AppColors.good;
      title = 'Sharing IRNet\'s VPN';
      detail = n == 0 ? 'Add a device to get it online.' : '${n == 1 ? '1 device' : '$n devices'} can go online through it.';
    } else if (share.route == ShareRoute.irnet) {
      // IRNet's VPN is off, and shared devices wait for it (the kill-switch
      // choice, in the user's words).
      icon = Icons.public_off;
      color = AppColors.warn;
      title = n == 0
          ? 'Waiting for IRNet\'s VPN'
          : n == 1
              ? 'The other device is cut off from the internet'
              : 'Other devices are cut off from the internet';
      detail = n == 0
          ? 'Devices you add go online once it\'s connected.'
          : vpn.isOn
              ? 'Back online once IRNet\'s VPN connects.'
              : 'IRNet\'s VPN is off. Connect it to get ${n == 1 ? 'it' : 'them'} back online.';
      action = connect;
    } else {
      // IRNet's VPN is off, and shared devices use this device's internet
      // (the regular-hotspot choice, in the user's words).
      icon = Icons.public;
      color = AppColors.accent;
      title = n == 0
          ? 'IRNet\'s VPN is off'
          : n == 1
              ? 'The other device is online as a regular hotspot'
              : 'Other devices are online as a regular hotspot';
      detail = n == 0
          ? 'Devices you add use this $_self\'s normal internet until it\'s connected.'
          : vpn.isOn
              ? 'Back on the VPN once it connects.'
              : 'IRNet\'s VPN is off, so ${n == 1 ? 'it uses' : 'they use'} this $_self\'s normal internet. Connect '
                  'it to put ${n == 1 ? 'it' : 'them'} back on the VPN.';
      action = connect;
    }
    return _StatusBox(icon: icon, color: color, title: title, detail: detail, action: action);
  }
}

/// A coloured box: an icon (or a spinner without one), a title, what it
/// means, and something to do about it.
class _StatusBox extends StatelessWidget {
  const _StatusBox({required this.icon, required this.color, required this.title, this.detail, this.action});
  final IconData? icon;
  final Color color;
  final String title;
  final String? detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final detail = this.detail;
    final action = this.action;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: icon == null
                ? SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: color))
                : Icon(icon, size: 18, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppText.ui(13, FontWeight.w600, color)),
                if (detail != null) ...[
                  const SizedBox(height: 2),
                  Text(detail, style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.4)),
                ],
                if (action != null) ...[const SizedBox(height: 10), action],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One answer to "When a VPN is turned off here", as a card to pick.
class _RouteOption extends StatelessWidget {
  const _RouteOption({
    required this.selected,
    required this.title,
    required this.onTap,
  });
  final bool selected;
  final String title;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      button: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: selected ? null : onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
            decoration: BoxDecoration(
              color: selected ? AppColors.accentSoft : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: selected ? const Color(0x8033D6C6) : AppColors.line2),
            ),
            child: Row(
              children: [
                Icon(selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                    size: 19, color: selected ? AppColors.accent : AppColors.text3),
                const SizedBox(width: 10),
                Expanded(child: Text(title, style: AppText.ui(13.5, FontWeight.w600, AppColors.text, height: 1.35))),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The fine print, folded away until asked for.
class _ShareTips extends StatefulWidget {
  const _ShareTips({required this.share});
  final ShareController share;

  @override
  State<_ShareTips> createState() => _ShareTipsState();
}

class _ShareTipsState extends State<_ShareTips> {
  bool _open = false;

  Widget _tip(IconData icon, String text) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 15, color: AppColors.text3),
            const SizedBox(width: 10),
            Expanded(child: Text(text, style: AppText.ui(11.5, FontWeight.w400, AppColors.text2, height: 1.45))),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                const Icon(Icons.lightbulb_outline, size: 15, color: AppColors.text3),
                const SizedBox(width: 8),
                Expanded(child: Text('Good to know', style: AppText.ui(12, FontWeight.w600, AppColors.text2))),
                Icon(_open ? Icons.expand_less : Icons.expand_more, size: 18, color: AppColors.text3),
              ],
            ),
          ),
        ),
        if (_open) ...[
          if (_isAndroid)
            _tip(Icons.notifications_none,
                'Sharing keeps running in the background with its own notification, so IRNet can be closed. Stop '
                'it there or here.')
          else
            _tip(Icons.computer,
                'Sharing runs while IRNet does (in the menu bar or tray). Keep this computer awake, and if the '
                'firewall asks whether "xray" may accept incoming connections, allow it.'),
          if (_isAndroid)
            _tip(Icons.wifi_tethering,
                'While sharing, IRNet runs a hotspot of its own for your other devices. Its name and password change '
                'each time it starts: if a device can\'t reconnect, scan the code again.'),
          _tip(Icons.vpn_lock,
              'Using another VPN app on this $_self too? Turn on its "Bypass LAN" (or allow LAN access), or devices '
              'can\'t reach this one.'),
          _tip(Icons.public,
              'With "Other devices stay online as a regular hotspot", if another VPN app is on this $_self, they go '
              'through that app while IRNet\'s VPN is off.'),
          _tip(Icons.lock_outline, 'Shared devices can\'t reach this $_self itself, or the network it\'s on.'),
          _tip(Icons.phone_iphone,
              'A device without IRNet (an iPhone, say) can join with the WireGuard app: Add a device › No IRNet on it?'),
        ],
      ],
    );
  }
}

class _SharedDeviceRow extends StatelessWidget {
  const _SharedDeviceRow({required this.device, required this.onRemove});
  final SharedDevice device;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final added = device.addedAt > 0 ? _ago(device.addedAt) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          const IconTile(
              icon: Icons.devices_other, size: 32, iconSize: 17, radius: 9, background: AppColors.card2, color: AppColors.text2),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(device.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: AppText.ui(13, FontWeight.w600, AppColors.text)),
                Text('${device.address}${added == null ? '' : ' · added $added'}',
                    style: AppText.mono(10.5, FontWeight.w400, AppColors.text3)),
              ],
            ),
          ),
          Tooltip(
            message: 'Remove',
            child: IconActionButton(icon: Icons.close, size: 30, onPressed: onRemove),
          ),
        ],
      ),
    );
  }
}

/// A numbered step in a short how-to.
class _ShareStep extends StatelessWidget {
  const _ShareStep({required this.number, required this.title, required this.body, this.action});
  final int number;
  final String title;
  final String body;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: const BoxDecoration(color: AppColors.accentSoft, shape: BoxShape.circle),
          child: Text('$number', style: AppText.mono(11, FontWeight.w700, AppColors.accent)),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: AppText.ui(13, FontWeight.w600, AppColors.text)),
              const SizedBox(height: 2),
              Text(body, style: AppText.ui(12, FontWeight.w400, AppColors.text2, height: 1.4)),
              if (action != null) ...[const SizedBox(height: 6), action!],
            ],
          ),
        ),
      ],
    );
  }
}

/// Opens the phone's hotspot settings (apps can't turn that hotspot on).
class _HotspotSettingsButton extends StatelessWidget {
  const _HotspotSettingsButton({required this.share});
  final ShareController share;

  @override
  Widget build(BuildContext context) {
    final host = share.host;
    return Align(
      alignment: Alignment.centerLeft,
      child: AppButton(
        label: 'Hotspot settings',
        icon: Icons.wifi_tethering,
        kind: AppButtonKind.ghostAccent,
        height: 30,
        onPressed: host == null
            ? null
            : () async {
                final opened = await host.openHotspotSettings();
                if (!opened && context.mounted) _toast(context, 'Open Settings › Hotspot yourself');
              },
      ),
    );
  }
}

/// Step 1 of adding a device on Android: the hotspot IRNet turned on for
/// the other devices, or what keeps it off and the way to fix it.
class _HotspotStep extends StatelessWidget {
  const _HotspotStep({required this.share});
  final ShareController share;

  static Widget _button(String label, IconData icon, VoidCallback onPressed) => Align(
        alignment: Alignment.centerLeft,
        child: AppButton(label: label, icon: icon, kind: AppButtonKind.ghostAccent, height: 30, onPressed: onPressed),
      );

  @override
  Widget build(BuildContext context) {
    final hotspot = share.hotspot;
    final wifi = hotspot.wifi;
    final access = share.hotspotAccess;
    if (hotspot.on && wifi != null) {
      return _ShareStep(
        number: 1,
        title: 'This phone\'s hotspot is on',
        body: 'IRNet turned on \u201c${wifi.ssid}\u201d for your other devices. IRNet there joins it by itself when '
            'it scans the code.',
        action: wifi.pass.isEmpty
            ? null
            : SelectableText('Password: ${wifi.pass}', style: AppText.mono(12, FontWeight.w500, AppColors.text2)),
      );
    }
    if (hotspot.starting) {
      return const _ShareStep(
        number: 1,
        title: 'Turning this phone\'s hotspot on…',
        body: 'IRNet turns on a hotspot for your other devices to join.',
      );
    }
    switch (hotspot.reason) {
      case 'permission':
        final location = access?.needsLocation ?? true;
        final blocked = access?.permission == 'blocked';
        return _ShareStep(
          number: 1,
          title: 'Let IRNet turn on a hotspot',
          body: location
              ? 'IRNet can turn on a hotspot for your other devices. Android asks for location access for that; '
                  'IRNet never reads where you are.'
              : 'IRNet can turn on a hotspot for your other devices. Android asks for the Nearby devices '
                  'permission for that.',
          action: _button(blocked ? 'Open IRNet\'s settings' : 'Allow', Icons.wifi_tethering, share.allowHotspot),
        );
      case 'location':
        return _ShareStep(
          number: 1,
          title: 'Turn on Location',
          body: 'Android starts IRNet\'s hotspot only while Location is on. IRNet never reads where you are.',
          action: _button('Location settings', Icons.location_on_outlined, share.openLocationSettings),
        );
      case 'wifi':
        return const _ShareStep(
          number: 1,
          title: 'Put both on the same Wi-Fi',
          body: 'This phone is on Wi-Fi, so put the other device on the same Wi-Fi.',
        );
      case 'busy':
        return _ShareStep(
          number: 1,
          title: 'Put both on the same network',
          body: 'This phone\'s own hotspot is on: join it from the other device, or put both on the same Wi-Fi.',
          action: _HotspotSettingsButton(share: share),
        );
      default:
        return _ShareStep(
          number: 1,
          title: 'Put both on the same network',
          body: 'Turn on this phone\'s hotspot and join it from the other device, or put both on the same Wi-Fi.',
          action: _HotspotSettingsButton(share: share),
        );
    }
  }
}

/// Pairing a device: a QR code to scan, and the same code to type.
class _AddDeviceDialog extends StatefulWidget {
  const _AddDeviceDialog({required this.share});
  final ShareController share;

  @override
  State<_AddDeviceDialog> createState() => _AddDeviceDialogState();
}

class _AddDeviceDialogState extends State<_AddDeviceDialog> {
  String? _error;
  List<ShareAddress>? _addresses;
  Timer? _refresh;
  late Future<void> _opened;

  /// A code was shown: with none now, its time ran out.
  bool _shown = false;

  void _open() {
    _shown = false;
    _opened = widget.share.openPairing().then<void>((_) {
      if (mounted) setState(() => _shown = true);
    }, onError: (Object e) {
      if (mounted) setState(() => _error = e is PairingException ? e.message : '$e');
    });
  }

  @override
  void initState() {
    super.initState();
    _open();
    unawaited(_loadAddresses());
    // IRNet's own hotspot (Android): on now, if it stopped or couldn't start.
    unawaited(widget.share.ensureHotspot(force: true));
    // The hotspot may come on while this is open (or be allowed, or the
    // location switch turned on): the QR code follows.
    _refresh = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_loadAddresses());
      unawaited(widget.share.ensureHotspot());
    });
  }

  Future<void> _loadAddresses() async {
    final a = await widget.share.addresses();
    String key(List<ShareAddress> l) => l.map((x) => x.address).join(',');
    final old = _addresses;
    if (mounted && (old == null || key(a) != key(old))) setState(() => _addresses = a);
  }

  @override
  void dispose() {
    _refresh?.cancel();
    // Once it's open, if this closes first.
    unawaited(_opened.whenComplete(widget.share.closePairing));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.share,
      builder: (context, _) {
        final share = widget.share;
        final addresses = _addresses ?? const <ShareAddress>[];
        final code = share.code;
        final invite = _addresses == null ? null : share.invite(addresses);
        final paired = share.lastPaired;
        final host = share.host;
        return AlertDialog(
          backgroundColor: AppColors.card,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16), side: const BorderSide(color: AppColors.line2)),
          title: Text('Add a device', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (host?.ownHotspot == true)
                    _HotspotStep(share: share)
                  else
                    _ShareStep(
                      number: 1,
                      title: 'Put both on the same network',
                      body: _isAndroid
                          ? 'Turn on this phone\'s hotspot and join it from the other device, or put both on the '
                              'same Wi-Fi.'
                          : 'Connect the other device to the same Wi-Fi or network as this computer (or to its '
                              'hotspot, if it has one).',
                      action: host?.canOpenHotspotSettings == true ? _HotspotSettingsButton(share: share) : null,
                    ),
                  const SizedBox(height: 14),
                  const _ShareStep(
                    number: 2,
                    title: 'Scan this code with it',
                    body: 'In IRNet on that device: VPN › Share › Use another device\'s VPN › Scan QR code.',
                  ),
                  const SizedBox(height: 18),
                  if (_error != null)
                    _Note(_error!, color: AppColors.bad)
                  else if (code == null && _shown) ...[
                    _Note('The code ran out: each one works for ${ShareController.pairingWindow.inMinutes} minutes.',
                        color: AppColors.warn),
                    const SizedBox(height: 12),
                    AppButton(
                      label: 'Show a new code',
                      icon: Icons.refresh,
                      kind: AppButtonKind.ghostAccent,
                      height: 36,
                      onPressed: () => setState(_open),
                    ),
                  ] else if (code == null || invite == null)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 40),
                      child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  else ...[
                    Center(child: QrCodeView(data: invite.toUri(), size: 200)),
                    const SizedBox(height: 12),
                    Center(
                      child: Text('or type this code',
                          style: AppText.ui(11.5, FontWeight.w400, AppColors.text3)),
                    ),
                    Center(
                      child: SelectableText(
                        '${code.substring(0, 3)} ${code.substring(3)}',
                        style: AppText.mono(30, FontWeight.w700, AppColors.accent).copyWith(letterSpacing: 4),
                      ),
                    ),
                  ],
                  if (_error == null && _addresses != null && addresses.isEmpty && !share.hotspot.starting) ...[
                    const SizedBox(height: 12),
                    _Note('This $_self isn\'t on a hotspot or Wi-Fi yet, so other devices can\'t reach it.',
                        color: AppColors.warn),
                  ],
                  if (paired != null) ...[
                    const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.check_circle, size: 16, color: AppColors.good),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text('$paired was added. For another device, scan the new code.',
                              style: AppText.ui(12, FontWeight.w500, AppColors.good, height: 1.4)),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    [
                      if (code != null) 'The code works while this window is open.',
                      if (addresses.isNotEmpty)
                        'Not found? Enter this $_self\'s address there: '
                            '${addresses.map((a) => '${a.address} (${a.label})').join(', ')}.',
                    ].join(' '),
                    style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.4),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => showDialog<void>(context: context, builder: (_) => _ShareQrDialog(share: share)),
              child: const Text('No IRNet on it?'),
            ),
            AppButton(label: 'Done', height: 36, onPressed: () => Navigator.pop(context)),
          ],
        );
      },
    );
  }
}

/// A WireGuard config as a QR code, for devices without IRNet.
class _ShareQrDialog extends StatefulWidget {
  const _ShareQrDialog({required this.share});
  final ShareController share;

  @override
  State<_ShareQrDialog> createState() => _ShareQrDialogState();
}

class _ShareQrDialogState extends State<_ShareQrDialog> {
  final _name = TextEditingController(text: 'iPhone');
  List<ShareAddress> _addresses = const [];
  ShareAddress? _endpoint;
  ShareQr? _qr;
  String? _error;
  bool _making = false;

  @override
  void initState() {
    super.initState();
    widget.share.addresses().then((a) {
      if (!mounted) return;
      setState(() {
        _addresses = a;
        _endpoint = a.isEmpty ? null : a.first;
      });
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _make() async {
    final endpoint = _endpoint;
    if (endpoint == null) return;
    setState(() {
      _making = true;
      _error = null;
    });
    try {
      final qr = await widget.share.makeQr(deviceName: _name.text, endpoint: endpoint);
      if (mounted) setState(() => _qr = qr);
    } catch (e) {
      if (mounted) setState(() => _error = e is PairingException ? e.message : '$e');
    } finally {
      if (mounted) setState(() => _making = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final qr = _qr;
    return AlertDialog(
      backgroundColor: AppColors.card,
      shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: AppColors.line2)),
      title: Text('A device without IRNet', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (qr == null) ...[
                Text(
                  'An iPhone, say, can use this VPN with the WireGuard app. Connect it to this $_self\'s hotspot or '
                  'Wi-Fi, make its QR code here, then in the WireGuard app tap + › Create from QR code.',
                  style: AppText.ui(12.5, FontWeight.w400, AppColors.text2, height: 1.45),
                ),
                if (widget.share.hotspot.wifi case final wifi?) ...[
                  const SizedBox(height: 14),
                  _HotspotJoinCard(wifi: wifi),
                ],
                const SizedBox(height: 14),
                TextField(
                  controller: _name,
                  style: AppText.ui(13, FontWeight.w500, AppColors.text),
                  decoration: const InputDecoration(labelText: 'Device name'),
                ),
                const SizedBox(height: 12),
                if (_addresses.isEmpty)
                  _Note('This $_self has no hotspot or Wi-Fi address right now. Turn the hotspot on, or join a '
                      'Wi-Fi network.', color: AppColors.warn)
                else
                  DropdownButtonFormField<ShareAddress>(
                    initialValue: _endpoint,
                    dropdownColor: AppColors.card2,
                    decoration: const InputDecoration(labelText: 'Reached at'),
                    items: [
                      for (final a in _addresses)
                        DropdownMenuItem(
                          value: a,
                          child: Text('${a.address} · ${a.label}', style: AppText.mono(12.5, FontWeight.w500, AppColors.text)),
                        ),
                    ],
                    onChanged: (a) => setState(() => _endpoint = a),
                  ),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  _Note(_error!, color: AppColors.bad),
                ],
              ] else ...[
                Center(child: QrCodeView(data: qr.conf, size: 240)),
                const SizedBox(height: 12),
                Text(
                  '${qr.device.name} is added and reaches this $_self at ${qr.endpoint}. If this $_self\'s address '
                  'changes (a new hotspot or network), make a new QR code: the WireGuard app can\'t look it up.',
                  style: AppText.ui(11.5, FontWeight.w400, AppColors.text3, height: 1.45),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (qr == null) ...[
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          AppButton(
            label: _making ? 'Making…' : 'Make QR code',
            height: 36,
            onPressed: _making || _endpoint == null ? null : _make,
          ),
        ] else
          AppButton(label: 'Done', height: 36, onPressed: () => Navigator.pop(context)),
      ],
    );
  }
}

/// IRNet's hotspot for a device without IRNet: its name and password, and
/// a Wi-Fi QR code its camera joins with.
class _HotspotJoinCard extends StatelessWidget {
  const _HotspotJoinCard({required this.wifi});
  final ShareWifi wifi;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.card2,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.line2),
      ),
      child: Row(
        children: [
          QrCodeView(data: wifi.toQr(), size: 104),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('This phone\'s hotspot', style: AppText.ui(12, FontWeight.w600, AppColors.text)),
                const SizedBox(height: 4),
                SelectableText(wifi.ssid, style: AppText.mono(12.5, FontWeight.w600, AppColors.text)),
                if (wifi.pass.isNotEmpty)
                  SelectableText('Password: ${wifi.pass}', style: AppText.mono(11.5, FontWeight.w500, AppColors.text2)),
                const SizedBox(height: 4),
                Text('Its camera joins it from this code.',
                    style: AppText.ui(11, FontWeight.w400, AppColors.text3, height: 1.35)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _JoinShareCard extends StatelessWidget {
  const _JoinShareCard({required this.state, required this.compact});
  final V2rayState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final joined = state.profiles.where((p) => p.share != null).toList();
    return AppCard(
      padding: EdgeInsets.all(compact ? 16 : 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _ShareCardHeader(
            icon: Icons.devices,
            title: 'Use another device\'s VPN',
            subtitle: 'Go online through a phone or computer that shares its IRNet VPN with you.',
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (_canUseCamera)
                AppButton(
                  label: 'Scan QR code',
                  icon: Icons.qr_code_scanner,
                  height: 38,
                  onPressed: () => scanAndJoinShare(context),
                ),
              AppButton(
                label: 'Enter code',
                icon: Icons.pin_outlined,
                kind: _canUseCamera ? AppButtonKind.outline : AppButtonKind.primary,
                height: 38,
                onPressed: () => showJoinShareDialog(context),
              ),
            ],
          ),
          if (joined.isNotEmpty) ...[
            const SizedBox(height: 18),
            const Overline('Joined'),
            const SizedBox(height: 4),
            for (final p in joined) _JoinedShareRow(profile: p, connection: state.connection),
          ],
        ],
      ),
    );
  }
}

/// A share this device joined: whether it's in use, and a button for it.
class _JoinedShareRow extends StatelessWidget {
  const _JoinedShareRow({required this.profile, required this.connection});
  final V2rayProfile profile;
  final V2rayConnection connection;

  @override
  Widget build(BuildContext context) {
    final c = connection;
    final mine = c.profileId == profile.id;
    final (String status, Color color) = c.changing && c.changingTo == profile.id && !mine
        ? ('Connecting…', AppColors.accent)
        : !mine
        ? ('Not in use', AppColors.text3)
        : c.isConnected && !c.reconnecting
            ? ('Connected', AppColors.good)
            : c.reconnecting
                ? ('Reconnecting…', AppColors.warn)
                : c.phase == ConnectionPhase.connecting
                    ? ('Connecting…', AppColors.accent)
                    : c.phase == ConnectionPhase.failed
                        ? (c.error ?? 'Couldn\'t connect', AppColors.bad)
                        : ('Not in use', AppColors.text3);
    final on = mine && c.isOn;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          IconTile(
            icon: Icons.wifi_tethering,
            size: 32,
            iconSize: 17,
            radius: 9,
            background: on ? AppColors.accentSoft : AppColors.card2,
            color: on ? AppColors.accent : AppColors.text2,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(profile.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: AppText.ui(13, FontWeight.w600, AppColors.text)),
                Text(status,
                    maxLines: 2, overflow: TextOverflow.ellipsis, style: AppText.ui(11.5, FontWeight.w500, color)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          on
              ? AppButton(label: 'Disconnect', kind: AppButtonKind.outline, height: 32, onPressed: bloc.v2ray.disconnect)
              : AppButton(
                  label: 'Connect',
                  kind: AppButtonKind.ghostAccent,
                  height: 32,
                  onPressed: c.isBusy || c.changing ? null : () => bloc.v2ray.connect(profile.id),
                ),
        ],
      ),
    );
  }
}

/// What the camera says it's scanning for.
const _scanTitle = 'Scan the sharing device\'s code';

/// Scans a sharing device's QR code with the camera, then joins its VPN. A
/// config's QR code (one made for the WireGuard app, say) is added as usual.
Future<void> scanAndJoinShare(BuildContext context) => runVpnImport(context, VpnImport.camera, scanTitle: _scanTitle);

/// Joins a shared VPN by its code, or the QR code scanned ([invite]), and
/// connects to it.
Future<void> showJoinShareDialog(BuildContext context, {ShareInvite? invite}) =>
    showDialog<void>(context: context, builder: (_) => _JoinShareDialog(invite: invite));

class _JoinShareDialog extends StatefulWidget {
  const _JoinShareDialog({this.invite});
  final ShareInvite? invite;

  @override
  State<_JoinShareDialog> createState() => _JoinShareDialogState();
}

class _JoinShareDialogState extends State<_JoinShareDialog> {
  final _code = TextEditingController();
  final _address = TextEditingController();
  bool _showAddress = false;
  bool _pairing = false;
  String? _error;

  /// The QR code being paired with.
  ShareInvite? _invite;

  /// Joining the sharing device's hotspot, or pairing.
  ShareJoinStep? _step;

  /// The config pairing added; it's being connected to.
  V2rayProfile? _joined;

  @override
  void initState() {
    super.initState();
    final invite = widget.invite;
    if (invite != null) {
      _pairing = true;
      _invite = invite;
      scheduleMicrotask(() => _join(invite: invite));
    }
  }

  @override
  void dispose() {
    _code.dispose();
    _address.dispose();
    super.dispose();
  }

  Future<void> _join({ShareInvite? invite}) async {
    final code = invite?.code ?? _code.text.replaceAll(RegExp(r'\s'), '');
    final address = invite == null && _showAddress ? _address.text : null;
    final via = invite != null ? 'qr' : (address != null ? 'address' : 'code');
    if (mounted) {
      setState(() {
        _pairing = true;
        _error = null;
        _invite = invite;
        _step = null;
      });
    }
    try {
      final profile = await bloc.v2ray.joinShare(code, address: address, invite: invite, onStep: (step) {
        if (mounted) setState(() => _step = step);
      });
      Analytics.event('vpn_share_join', {'via': via, 'result': 'ok'});
      if (mounted) setState(() => _joined = profile);
    } catch (e) {
      Analytics.event('vpn_share_join', {'via': via, 'result': 'failed'});
      if (mounted) setState(() => _error = e is PairingException ? e.message : '$e');
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _scan() async {
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        settings: const RouteSettings(name: 'Share QR scan'),
        builder: (_) => const QrScanScreen(title: _scanTitle),
        fullscreenDialog: true,
      ),
    );
    if (text == null || !mounted) return;
    final invite = ShareInvite.parse(text);
    if (invite == null) {
      setState(() => _error = 'That isn\'t a sharing code. On the sharing device: Share this VPN › Add a device.');
      return;
    }
    await _join(invite: invite);
  }

  @override
  Widget build(BuildContext context) {
    final joined = _joined;
    final valid = ShareNet.isCode(_code.text.replaceAll(RegExp(r'\s'), ''));
    final Widget body;
    if (joined != null) {
      body = _JoinedStatus(profile: joined);
    } else if (_pairing) {
      final name = _invite?.hostName ?? '';
      final wifi = _step == ShareJoinStep.joiningWifi ? _invite?.wifi : null;
      body = Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Row(
          children: [
            const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                      wifi != null
                          ? 'Joining \u201c${wifi.ssid}\u201d…'
                          : (name.isEmpty ? 'Pairing…' : 'Pairing with $name…'),
                      style: AppText.ui(13, FontWeight.w500, AppColors.text)),
                  if (wifi != null) ...[
                    const SizedBox(height: 3),
                    Text('The sharing device\'s hotspot. Tap Connect if Android asks.',
                        style: AppText.ui(11.5, FontWeight.w400, AppColors.text3, height: 1.35)),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    } else {
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _canUseCamera && _isAndroid
                ? 'Scan the QR code on the sharing device: IRNet joins its hotspot by itself. Or join its hotspot or '
                    'Wi-Fi yourself, then type its code.'
                : _canUseCamera
                    ? 'Join the sharing device\'s hotspot or Wi-Fi first. Then scan the QR code it shows, or type '
                        'its code.'
                    : 'Join the sharing device\'s hotspot or Wi-Fi first, then type the code it shows.',
            style: AppText.ui(12.5, FontWeight.w400, AppColors.text2, height: 1.45),
          ),
          const SizedBox(height: 14),
          if (_canUseCamera) ...[
            AppButton(label: 'Scan QR code', icon: Icons.qr_code_scanner, height: 42, expand: true, onPressed: _scan),
            const SizedBox(height: 14),
            Row(
              children: [
                const Expanded(child: Divider(color: AppColors.line2, height: 1)),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Text('or type the code', style: AppText.ui(11, FontWeight.w400, AppColors.text3)),
                ),
                const Expanded(child: Divider(color: AppColors.line2, height: 1)),
              ],
            ),
            const SizedBox(height: 6),
          ],
          TextField(
            controller: _code,
            autofocus: !_canUseCamera,
            keyboardType: TextInputType.number,
            maxLength: 7,
            textAlign: TextAlign.center,
            style: AppText.mono(26, FontWeight.w700, AppColors.text).copyWith(letterSpacing: 4),
            decoration: const InputDecoration(hintText: '000000', counterText: ''),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              if (valid && !_pairing) _join();
            },
          ),
          const SizedBox(height: 10),
          if (_showAddress)
            TextField(
              controller: _address,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: AppText.mono(13, FontWeight.w500, AppColors.text),
              decoration: const InputDecoration(labelText: 'Sharing device\'s address', hintText: '192.168.43.1'),
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() => _showAddress = true),
                child: const Text('Not found? Enter its address'),
              ),
            ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            _Note(_error!, color: AppColors.bad),
          ],
        ],
      );
    }
    return AlertDialog(
      backgroundColor: AppColors.card,
      shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: AppColors.line2)),
      title: Text('Use another device\'s VPN', style: AppText.ui(16, FontWeight.w700, AppColors.text)),
      content: SizedBox(width: 380, child: SingleChildScrollView(child: body)),
      actions: joined != null
          ? [AppButton(label: 'Done', height: 36, onPressed: () => Navigator.pop(context))]
          : [
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
              if (!_pairing)
                AppButton(label: 'Connect', height: 36, onPressed: valid ? () => _join() : null),
            ],
    );
  }
}

/// After pairing: the connection to the shared VPN as it comes up.
class _JoinedStatus extends StatelessWidget {
  const _JoinedStatus({required this.profile});
  final V2rayProfile profile;

  Widget _line(Widget lead, Color color, String text) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 18, height: 18, child: lead),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: AppText.ui(13, FontWeight.w500, color, height: 1.4))),
        ],
      );

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<V2rayState>(
      stream: bloc.v2ray.state,
      initialData: bloc.v2ray.value,
      builder: (context, snapshot) {
        final c = (snapshot.data ?? bloc.v2ray.value).connection;
        final mine = c.profileId == profile.id;
        const done = Icon(Icons.check_circle, size: 18, color: AppColors.good);
        final List<Widget> now;
        if (mine && c.isConnected && !c.reconnecting) {
          now = [_line(done, AppColors.good, 'Connected. This $_self now goes online through it.')];
        } else if ((mine && c.isOn) || c.changingTo == profile.id) {
          now = [
            _line(const CircularProgressIndicator(strokeWidth: 2), AppColors.text,
                c.reconnecting ? 'Reconnecting to it…' : 'Connecting to it…'),
          ];
        } else {
          // A VPN that was on stays on with its own config when it can't
          // change to this one.
          final failed = (mine && c.phase == ConnectionPhase.failed) || c.changeError != null;
          now = [
            _line(Icon(failed ? Icons.error_outline : Icons.info_outline, size: 18, color: failed ? AppColors.bad : AppColors.text2),
                failed ? AppColors.bad : AppColors.text2, failed ? (c.changeError ?? c.error ?? 'Couldn\'t connect.') : 'Not connected.'),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                label: failed ? 'Try again' : 'Connect',
                icon: Icons.power_settings_new,
                kind: AppButtonKind.ghostAccent,
                height: 34,
                onPressed: c.isBusy ? null : () => bloc.v2ray.connect(profile.id),
              ),
            ),
          ];
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _line(done, AppColors.text, 'Paired. “${profile.name}” is added to your configs.'),
            const SizedBox(height: 12),
            ...now,
          ],
        );
      },
    );
  }
}
