import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ir_net/main.dart';
import 'package:ir_net/utils/app_info.dart';
import 'package:ir_net/utils/firebase.dart';
import 'package:ir_net/utils/platform.dart';
import 'package:window_manager/window_manager.dart';

import 'components.dart';
import 'connection_widgets.dart';
import 'contact_widgets.dart';
import 'leak_widgets.dart';
import 'sections.dart';
import 'settings_widgets.dart';
import 'theme.dart';
import 'update_banner.dart';
import 'vpn_widgets.dart';

/// Top-level chrome: desktop gets a sidebar, mobile gets a bottom nav bar.
class AppShell extends StatelessWidget {
  const AppShell({super.key});

  /// Renders the phone layout on any host (tests).
  @visibleForTesting
  static bool? mobileOverride;

  @override
  Widget build(BuildContext context) {
    return (mobileOverride ?? PlatformUtils.isMobile) ? const _MobileShell() : const _DesktopShell();
  }
}

class _NavItem {
  const _NavItem(this.title, this.icon, {this.showChip = true, this.custom});
  final String title;
  final IconData? icon;
  final bool showChip;

  /// An icon that isn't a font glyph (Kerio Control's shield).
  final Widget Function(double size, Color color)? custom;

  Widget iconWidget(double size, Color color) => custom?.call(size, color) ?? Icon(icon, size: size, color: color);
}

Widget _kerioIcon(double size, Color color) => KerioIcon(size: size, color: color);

const _navItems = <_NavItem>[
  _NavItem('Overview', Icons.grid_view_rounded),
  _NavItem('VPN', Icons.vpn_lock_outlined),
  _NavItem('Site leaks', Icons.verified_user_outlined),
  _NavItem('Connection', Icons.public),
  _NavItem('Kerio control', null, custom: _kerioIcon),
  _NavItem('Speed test', Icons.speed),
  _NavItem('Network quality', Icons.network_check),
  _NavItem('Call quality', Icons.headset_mic_outlined),
  _NavItem('Data usage', Icons.data_usage),
  _NavItem('Settings', Icons.settings_outlined, showChip: false),
  _NavItem('Contact', Icons.contact_support_outlined, showChip: false),
];

// ───────────────────────────── Desktop ─────────────────────────────

class _DesktopShell extends StatefulWidget {
  const _DesktopShell();

  @override
  State<_DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<_DesktopShell> {
  final _history = <int>[0];
  int _cursor = 0;
  int get _index => _history[_cursor];

  /// Holds the history shortcuts; everything in the window is inside it.
  final _scope = FocusScopeNode(debugLabel: 'Desktop shell');

  static const _navigation = MethodChannel('ir_net/desktop_navigation');
  static const _historyKeys = {
    SingleActivator(LogicalKeyboardKey.browserBack): -1,
    SingleActivator(LogicalKeyboardKey.browserForward): 1,
    SingleActivator(LogicalKeyboardKey.bracketLeft, meta: true): -1,
    SingleActivator(LogicalKeyboardKey.bracketRight, meta: true): 1,
    SingleActivator(LogicalKeyboardKey.arrowLeft, meta: true): -1,
    SingleActivator(LogicalKeyboardKey.arrowRight, meta: true): 1,
    SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): -1,
    SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): 1,
  };

  @override
  void initState() {
    super.initState();
    if (PlatformUtils.isDesktop) {
      _navigation.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'back': _moveInHistory(-1);
          case 'forward': _moveInHistory(1);
        }
      });
    }
  }

  @override
  void dispose() {
    if (PlatformUtils.isDesktop) _navigation.setMethodCallHandler(null);
    _scope.dispose();
    super.dispose();
  }

  /// A mouse click takes keyboard focus off a button, sidebar item or row,
  /// as in a browser. Clicking doesn't move focus in Flutter, so an item
  /// that arrow keys or Tab had focused kept its gray highlight after
  /// another one was clicked. A text field keeps its focus when clicked (a
  /// click outside one already unfocuses it). It runs after the click, so a
  /// widget that takes focus on the click keeps it.
  void _dropKeyboardFocusOnClick() {
    final focused = FocusManager.instance.primaryFocus;
    if (focused == null || focused == _scope || !focused.ancestors.contains(_scope)) return;
    if (focused.context?.findAncestorStateOfType<EditableTextState>() != null) return;
    Timer.run(() {
      if (mounted && focused.hasPrimaryFocus) focused.unfocus();
    });
  }

  void _select(int index) {
    if (_index == index) return;
    setState(() {
      _history.removeRange(_cursor + 1, _history.length);
      _history.add(index);
      _cursor++;
    });
  }

  bool _moveInHistory(int step) {
    final next = _cursor + step;
    if (next < 0 || next >= _history.length || ModalRoute.isCurrentOf(context) != true) return false;
    setState(() => _cursor = next);
    return true;
  }

  void _backToOverview() => setState(() => _cursor = _history.lastIndexOf(0, _cursor));

  KeyEventResult _onNavigationKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    for (final entry in _historyKeys.entries) {
      if (!entry.key.accepts(event, HardwareKeyboard.instance)) continue;
      final arrow = event.logicalKey == LogicalKeyboardKey.arrowLeft || event.logicalKey == LogicalKeyboardKey.arrowRight;
      if (arrow && FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null) {
        return KeyEventResult.ignored;
      }
      return _moveInHistory(entry.value) ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }

  Widget _sectionBody(int index) {
    switch (index) {
      case 0:
        return OverviewSection(
          onOpenConnection: () => _select(3),
          onOpenVpn: () => _select(1),
          onOpenLeaks: () => _select(2),
          onOpenBalance: () => _select(4),
          onOpenSpeed: () => _select(5),
          onOpenQuality: () => _select(6),
          onOpenUsage: () => _select(8),
        );
      case 1:
        return const VpnSection();
      case 2:
        return const LeakSection();
      case 3:
        return const ConnectionSection();
      case 4:
        return const BalanceSection();
      case 5:
        return const SpeedSection();
      case 6:
        return const QualitySection();
      case 7:
        return const CallQualitySection();
      case 8:
        return const UsageSection();
      case 9:
        return const SettingsView();
      default:
        return const ContactSection();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = _navItems[_index];
    final page = Scaffold(
      body: Row(
        children: [
          _sidebar(),
          Expanded(
            child: Column(
              children: [
                _header(item),
                Expanded(
                  child: SingleChildScrollView(
                    key: PageStorageKey(_index),
                    padding: const EdgeInsets.all(20),
                    child: _sectionBody(_index),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    if (!PlatformUtils.isDesktop) return page;
    return FocusScope(
      node: _scope,
      autofocus: true,
      onKeyEvent: _onNavigationKey,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (event) {
          if (event.kind != PointerDeviceKind.mouse) return;
          _dropKeyboardFocusOnClick();
          switch (event.buttons) {
            case kBackMouseButton: _moveInHistory(-1);
            case kForwardMouseButton: _moveInHistory(1);
          }
        },
        child: page,
      ),
    );
  }

  Widget _sidebar() {
    return Container(
      width: 240,
      decoration: const BoxDecoration(
        color: AppColors.panel,
        border: Border(right: BorderSide(color: AppColors.line)),
      ),
      padding: EdgeInsets.fromLTRB(12, PlatformUtils.hiddenTitleBar ? 0 : 16, 12, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _moveWindow(
            Padding(
              // On macOS the window buttons sit above the brand.
              padding: EdgeInsets.fromLTRB(8, PlatformUtils.hiddenTitleBar ? 42 : 6, 8, 18),
              child: BrandMark(version: AppInfo.version),
            ),
          ),
          // Scrolls in a short window rather than pushing the buttons out.
          Expanded(
            child: SingleChildScrollView(
              primary: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (var i = 0; i < _navItems.length; i++) _navTile(i)],
              ),
            ),
          ),
          // A newer release on GitHub (nothing when up to date).
          const UpdateBanner(),
          const SizedBox(height: 9),
          Row(
            children: [
              Expanded(
                child: AppButton(
                  label: 'Refresh',
                  icon: Icons.refresh,
                  kind: AppButtonKind.outline,
                  height: 38,
                  expand: true,
                  onPressed: bloc.onRefreshButtonClick,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AppButton(
                  label: 'Exit',
                  icon: Icons.logout,
                  kind: AppButtonKind.danger,
                  height: 38,
                  expand: true,
                  onPressed: bloc.onExitClick,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _navTile(int i) {
    final item = _navItems[i];
    final active = i == _index;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Material(
        color: active ? AppColors.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(11),
        child: InkWell(
          borderRadius: BorderRadius.circular(11),
          onTap: () => _select(i),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
            child: Row(
              children: [
                item.iconWidget(18, active ? AppColors.accent : AppColors.text2),
                const SizedBox(width: 12),
                Text(
                  item.title,
                  style: AppText.ui(
                      13, active ? FontWeight.w600 : FontWeight.w500, active ? AppColors.accent : AppColors.text2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Without a title bar (macOS), the top strip is what moves the window;
  /// a double-click zooms it, as the title bar's would.
  Widget _moveWindow(Widget child) => PlatformUtils.hiddenTitleBar ? DragToMoveArea(child: child) : child;

  Widget _header(_NavItem item) {
    return Container(
      height: 64,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AppColors.line)),
      ),
      child: Row(
        children: [
          if (PlatformUtils.isDesktop && _index != 0) ...[
            Tooltip(
              message: 'Back to Overview',
              child: IconActionButton(icon: Icons.arrow_back, onPressed: _backToOverview),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: _moveWindow(SizedBox.expand(
              child: Row(children: [
                Expanded(child: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: AppText.ui(20, FontWeight.w700, AppColors.text))),
                if (item.showChip) const ConnectionChip(),
              ]),
            )),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── Mobile ─────────────────────────────

class _MobileTab {
  const _MobileTab(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// Data usage has a tab only where the OS reports per-app traffic.
/// The bottom bar. Leaks, Data usage, Speed test, Kerio control and Contact
/// open from their cards on Home as screens of their own.
const _mobileTabs = <_MobileTab>[
  _MobileTab('Home', Icons.grid_view_rounded),
  _MobileTab('VPN', Icons.vpn_lock_outlined),
  _MobileTab('Quality', Icons.network_check),
];

int _mobileIndex(String label) => _mobileTabs.indexWhere((t) => t.label == label);

class _MobileShell extends StatefulWidget {
  const _MobileShell();

  @override
  State<_MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<_MobileShell> {
  int _index = 0;

  /// Tabs are pages: swipe left/right to move between them.
  final _pages = PageController();

  @override
  void initState() {
    super.initState();
    Analytics.tab(_mobileTabs[_index].label);
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  /// Shows tab [i]: slides to a neighbour, jumps further (sliding past every
  /// tab in between would flash them all).
  void _go(int i) {
    if (i < 0 || i >= _mobileTabs.length || !_pages.hasClients) return;
    setState(() => _index = i);
    final from = _pages.page?.round() ?? _index;
    if ((i - from).abs() == 1) {
      _pages.animateToPage(i, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
    } else {
      _pages.jumpToPage(i);
    }
  }

  void _openConnection() {
    Navigator.of(context).push(
      MaterialPageRoute(
        settings: const RouteSettings(name: 'Connection'),
        builder: (_) => const _MobileConnectionScreen(),
      ),
    );
  }

  /// A section without a tab, as its own screen over Home.
  void _openSection(String title, Widget body, {Widget? trailing}) {
    Navigator.of(context).push(MaterialPageRoute(
      // The screen's name in Analytics.
      settings: RouteSettings(name: title),
      builder: (context) => Scaffold(
        body: SafeArea(
          child: _page(title, body, trailing: trailing, onBack: () => Navigator.of(context).pop()),
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    // Back from another tab returns to Home instead of leaving the app.
    return PopScope(
      canPop: _index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _go(0);
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: PageView(
            controller: _pages,
            onPageChanged: (i) {
              setState(() => _index = i);
              Analytics.tab(_mobileTabs[i].label);
            },
            children: [
              for (final page in [
                _homeTab(),
                _page('VPN', const VpnSection(compact: true), onBack: () => _go(0)),
                _page('Network quality', const QualitySection(compact: true), onBack: () => _go(0)),
              ])
                _KeepAlive(child: page),
            ],
          ),
        ),
        bottomNavigationBar: _bottomNav(),
      ),
    );
  }

  Widget _homeTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: BrandMark(
                  size: 24,
                  tagline: 'freedom does not have a price',
                  version: AppInfo.version,
                ),
              ),
              const SizedBox(width: 12),
              AppButton(
                label: 'Refresh',
                icon: Icons.refresh,
                kind: AppButtonKind.outline,
                height: 34,
                onPressed: bloc.onRefreshButtonClick,
              ),
              const SizedBox(width: 8),
              IconActionButton(icon: Icons.logout, danger: true, onPressed: bloc.onExitClick),
            ],
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: UpdateBanner(compact: true),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: OverviewSection(
              compact: true,
              onOpenConnection: _openConnection,
              onOpenVpn: () => _go(_mobileIndex('VPN')),
              onOpenQuality: () => _go(_mobileIndex('Quality')),
              onOpenLeaks: () =>
                  _openSection('Site leaks', const LeakSection(compact: true), trailing: const _LeakOkPill()),
              onOpenUsage: () => _openSection('Data usage', const UsageSection(compact: true)),
              onOpenSpeed: () => _openSection('Speed test', const SpeedSection(compact: true)),
              onOpenCalls: () => _openSection('Call quality', const CallQualitySection(compact: true)),
              onOpenBalance: () => _openSection('Kerio control', const BalanceSection(compact: true)),
              onOpenContact: () => _openSection('Contact', const ContactSection(compact: true)),
            ),
          ),
        ),
      ],
    );
  }

  Widget _page(String title, Widget body, {Widget? trailing, required VoidCallback onBack}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Row(
            children: [
              // Returns to Home (tabs open from Home's cards as well as the
              // bottom bar; the other sections only from Home).
              IconActionButton(icon: Icons.arrow_back, onPressed: onBack),
              const SizedBox(width: 12),
              Text(title, style: AppText.ui(19, FontWeight.w700, AppColors.text)),
              if (trailing != null) ...[const Spacer(), trailing],
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: body,
          ),
        ),
      ],
    );
  }

  Widget _bottomNav() {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.panel,
        border: Border(top: BorderSide(color: AppColors.line)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 62,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              for (var i = 0; i < _mobileTabs.length; i++) _navButton(i),
            ],
          ),
        ),
      ),
    );
  }

  Widget _navButton(int i) {
    final tab = _mobileTabs[i];
    final active = i == _index;
    final color = active ? AppColors.accent : AppColors.text3;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _go(i),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(tab.icon, size: 20, color: color),
            const SizedBox(height: 4),
            Text(tab.label, style: AppText.ui(9.5, FontWeight.w500, color)),
          ],
        ),
      ),
    );
  }
}

/// Keeps a tab's state (scroll position, sub-tabs, text being typed) when it
/// scrolls out of the page view, as the stack of tabs did before.
class _KeepAlive extends StatefulWidget {
  const _KeepAlive({required this.child});
  final Widget child;

  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class _LeakOkPill extends StatelessWidget {
  const _LeakOkPill();

  @override
  Widget build(BuildContext context) {
    return LeakStatusBuilder(
      builder: (context, sites, services) {
        final counts = LeakCounts.from(sites, services);
        final allOk = counts.unreachable == 0 && counts.total > 0;
        return Pill(
          label: '${counts.reachable} / ${counts.total} OK',
          dotColor: allOk ? AppColors.good : AppColors.warn,
          textColor: allOk ? AppColors.good : AppColors.warn,
          background: allOk ? AppColors.goodSoft : const Color(0x1FFBBF24),
        );
      },
    );
  }
}

class _MobileConnectionScreen extends StatelessWidget {
  const _MobileConnectionScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Row(
                children: [
                  IconActionButton(icon: Icons.arrow_back, onPressed: () => Navigator.of(context).pop()),
                  const SizedBox(width: 12),
                  Text('Connection', style: AppText.ui(17, FontWeight.w700, AppColors.text)),
                ],
              ),
            ),
            const Expanded(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(16, 8, 16, 24),
                child: ConnectionSection(compact: true),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
