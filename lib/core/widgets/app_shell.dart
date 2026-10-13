import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:tayra/core/router/app_router.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/layout/responsive.dart';
import 'package:tayra/features/settings/settings_provider.dart';
import 'package:tayra/core/widgets/logo_widget.dart';
import 'package:tayra/core/widgets/offline_banner.dart';
import 'package:tayra/features/player/mini_player.dart';
import 'package:tayra/features/player/player_provider.dart';
import 'package:tayra/features/player/queue_screen.dart';
import 'package:tayra/features/search/search_screen.dart';
import 'package:tayra/core/widgets/side_panel.dart';

/// The main app shell with adaptive navigation:
/// - Compact (< 600px):  bottom navigation bar + mini-player
/// - Medium/Expanded (>= 600px): side NavigationRail + now-playing panel
class AppShell extends ConsumerWidget {
  final Widget child;

  const AppShell({super.key, required this.child});

  static const tabs = [
    (icon: Icons.home_rounded, activeIcon: Icons.home_rounded, label: 'Home'),
    (
      icon: Icons.people_outline_rounded,
      activeIcon: Icons.people_rounded,
      label: 'Artists',
    ),
    (
      icon: Icons.library_music_outlined,
      activeIcon: Icons.library_music,
      label: 'Albums',
    ),
    (icon: Icons.radio_outlined, activeIcon: Icons.radio, label: 'Radios'),
    (
      icon: Icons.podcasts_rounded,
      activeIcon: Icons.podcasts_rounded,
      label: 'Podcasts',
    ),
    (
      icon: Icons.queue_music_rounded,
      activeIcon: Icons.queue_music_rounded,
      label: 'Playlists',
    ),
    (
      icon: Icons.favorite_border_rounded,
      activeIcon: Icons.favorite_rounded,
      label: 'Favorites',
    ),
  ];

  static const paths = [
    '/',
    '/artists',
    '/browse',
    '/radios',
    '/podcasts',
    '/playlists',
    '/favorites',
  ];

  int _currentIndex(BuildContext context) {
    final location = GoRouterState.of(context).matchedLocation;
    for (var i = 1; i < paths.length; i++) {
      if (location == paths[i] || location.startsWith('${paths[i]}/')) {
        return i;
      }
    }
    return 0;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentIndex = _currentIndex(context);
    final hasTrack = ref.watch(
      playerProvider.select((s) => s.currentTrack != null),
    );
    final queueCompleted = ref.watch(
      playerProvider.select((s) => s.queueCompleted),
    );
    final stashCount =
        ref.watch(stashedQueuesProvider).asData?.value.length ?? 0;
    final useSideNav = Responsive.useSideNavigation(context);
    final pinnedIndices = ref.watch(
      settingsProvider.select((s) => s.mobilePinnedTabIndices),
    );

    // All tab routes are nested under "/" (home) so navigating to a tab via
    // context.go pushes the tab page on top of home rather than replacing it.
    // The system back button pops naturally back to home (with its state
    // preserved), so no PopScope redirect logic is needed.
    if (useSideNav) {
      return _buildDesktopLayout(
        context,
        ref,
        currentIndex,
        hasTrack,
        queueCompleted,
        stashCount,
      );
    }
    return _buildMobileLayout(
      context,
      ref,
      currentIndex,
      hasTrack,
      queueCompleted,
      stashCount,
      pinnedIndices,
    );
  }

  // ── Desktop / tablet layout with NavigationRail ───────────────────────

  Widget _buildDesktopLayout(
    BuildContext context,
    WidgetRef ref,
    int currentIndex,
    bool hasTrack,
    bool queueCompleted,
    int stashCount,
  ) {
    final isExpanded = Responsive.isExpanded(context);
    final showPanel = isExpanded && (hasTrack || stashCount > 0);

    return Scaffold(
      backgroundColor: AppTheme.background,
      body: Row(
        children: [
          // ── Navigation Rail ──
          _DesktopNavRail(
            currentIndex: currentIndex,
            extended: isExpanded,
            onDestinationSelected: (i) {
              // Dismiss popup routes attached to both the shell and root
              // navigators before changing tabs so they don't remain.
              final nested = shellNavigatorKey.currentState;
              if (nested != null) {
                nested.popUntil((route) => route is! PopupRoute);
              }
              try {
                Navigator.of(
                  context,
                  rootNavigator: true,
                ).popUntil((route) => route is! PopupRoute);
              } catch (_) {}
              context.go(paths[i]);
            },
          ),

          // ── Divider ──
          const VerticalDivider(
            width: 1,
            thickness: 0.5,
            color: AppTheme.divider,
          ),

          // ── Main content area ──
          // top: false so album/artist/now-playing gradients can paint into
          // the status bar zone. Screens with AppBars or viewPadding already
          // keep their chrome below the system icons.
          Expanded(
            child: SafeArea(
              top: false,
              bottom: false,
              child: Column(
                children: [const OfflineStatusBar(), Expanded(child: child)],
              ),
            ),
          ),

          // ── Side panel: now-playing when a track is loaded, or stash inbox ──
          if (showPanel) ...[
            const VerticalDivider(
              width: 1,
              thickness: 0.5,
              color: AppTheme.divider,
            ),
            const SizedBox(width: 340, child: SidePanel()),
          ],
        ],
      ),

      // Show mini-player or stash bar at bottom on medium (tablet) sizes
      bottomNavigationBar:
          !isExpanded && (hasTrack || stashCount > 0)
              ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if ((!hasTrack || queueCompleted) && stashCount > 0)
                    _StashAccessBar(stashCount: stashCount),
                  if (hasTrack) const MiniPlayer(),
                ],
              )
              : null,
    );
  }

  // ── Mobile layout with bottom navigation ──────────────────────────────

  Widget _buildMobileLayout(
    BuildContext context,
    WidgetRef ref,
    int currentIndex,
    bool hasTrack,
    bool queueCompleted,
    int stashCount,
    Set<int> pinnedIndices,
  ) {
    final primaryIndices = [
      0,
      ...pinnedIndices.where((i) => i >= 1 && i < tabs.length).toList()..sort(),
    ];
    return Scaffold(
      backgroundColor: AppTheme.background,
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [const OfflineStatusBar(), Expanded(child: child)],
        ),
      ),
      // One black dock for the stash bar, mini-player and tabs, separated
      // from the page by a single hairline.
      bottomNavigationBar: DecoratedBox(
        decoration: const BoxDecoration(
          color: AppTheme.background,
          border: Border(top: BorderSide(color: AppTheme.divider, width: 0.5)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if ((!hasTrack || queueCompleted) && stashCount > 0)
              _StashAccessBar(stashCount: stashCount),
            if (hasTrack) const MiniPlayer(),
            // Material (not a plain coloured box) so the tabs' ink ripples
            // are painted on this surface instead of underneath it.
            Material(
              color: AppTheme.background,
              child: SafeArea(
                top: false,
                child: SizedBox(
                  height: 64,
                  child: Row(
                    children: [
                      for (final i in primaryIndices)
                        Expanded(
                          child: _BottomNavItem(
                            icon: tabs[i].icon,
                            activeIcon: tabs[i].activeIcon,
                            label: tabs[i].label,
                            selected: i == currentIndex,
                            onTap: () {
                              final nested = shellNavigatorKey.currentState;
                              if (nested != null) {
                                nested.popUntil(
                                  (route) => route is! PopupRoute,
                                );
                              }
                              try {
                                Navigator.of(
                                  context,
                                  rootNavigator: true,
                                ).popUntil((route) => route is! PopupRoute);
                              } catch (_) {}
                              context.go(paths[i]);
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Bottom navigation item ──────────────────────────────────────────────

class _BottomNavItem extends StatelessWidget {
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _BottomNavItem({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppTheme.primary : AppTheme.onBackgroundSubtle;

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
              width: 56,
              height: 30,
              decoration: BoxDecoration(
                color:
                    selected
                        ? AppTheme.selectionFill
                        : AppTheme.selectionFill.withValues(alpha: 0),
                borderRadius: BorderRadius.circular(15),
              ),
              child: Icon(selected ? activeIcon : icon, color: color, size: 22),
            ),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 11,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Stash Access Bar ────────────────────────────────────────────────────

/// Compact bar shown above the bottom nav on mobile when nothing is playing
/// but there are stashed queues. Tapping it opens the stash sheet.
class _StashAccessBar extends ConsumerWidget {
  final int stashCount;

  const _StashAccessBar({required this.stashCount});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Material(
      color: AppTheme.background,
      child: InkWell(
        onTap: () => showStashedQueuesSheet(context, ref),
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              const Icon(
                Icons.inbox_outlined,
                color: AppTheme.primary,
                size: 18,
              ),
              const SizedBox(width: 12),
              Text(
                '$stashCount stashed queue${stashCount == 1 ? '' : 's'}',
                style: const TextStyle(
                  color: AppTheme.onBackground,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              const Icon(
                Icons.chevron_right_rounded,
                color: AppTheme.onBackgroundSubtle,
                size: 18,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Desktop Navigation Rail ─────────────────────────────────────────────

class _DesktopNavRail extends StatelessWidget {
  final int currentIndex;
  final bool extended;
  final ValueChanged<int> onDestinationSelected;

  const _DesktopNavRail({
    required this.currentIndex,
    required this.extended,
    required this.onDestinationSelected,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: extended ? 208 : 68,
      color: AppTheme.background,
      child: SafeArea(
        right: false,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: extended ? 12 : 10),
          child: Column(
            children: [
              // Wordmark
              Padding(
                padding: EdgeInsets.fromLTRB(extended ? 10 : 0, 18, 0, 14),
                child: Row(
                  mainAxisAlignment:
                      extended
                          ? MainAxisAlignment.start
                          : MainAxisAlignment.center,
                  children: [
                    const LogoWidget(size: 30, borderRadius: 9),
                    if (extended) ...[
                      const SizedBox(width: 12),
                      const Text(
                        'Tayra',
                        style: TextStyle(
                          color: AppTheme.onBackground,
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              // Destinations - make this area scrollable so the sidebar doesn't
              // overflow on very short windows (e.g. landscape phones).
              Expanded(
                child: SingleChildScrollView(
                  physics: const ClampingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (int i = 0; i < AppShell.tabs.length; i++)
                        _RailItem(
                          icon:
                              i == currentIndex
                                  ? AppShell.tabs[i].activeIcon
                                  : AppShell.tabs[i].icon,
                          label: AppShell.tabs[i].label,
                          selected: i == currentIndex,
                          extended: extended,
                          onTap: () => onDestinationSelected(i),
                        ),
                    ],
                  ),
                ),
              ),

              // trailing search + settings full-width buttons
              _RailItem(
                icon: Icons.search_rounded,
                label: 'Search',
                extended: extended,
                onTap: () => SearchScreen.show(context),
              ),
              _RailItem(
                icon: Icons.settings_outlined,
                label: 'Settings',
                extended: extended,
                onTap: () => context.push('/settings'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final bool extended;
  final VoidCallback onTap;

  const _RailItem({
    required this.icon,
    required this.label,
    required this.extended,
    required this.onTap,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final item = Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: double.infinity,
            padding: EdgeInsets.symmetric(
              horizontal: extended ? 12 : 8,
              vertical: 11,
            ),
            decoration: BoxDecoration(
              color:
                  selected
                      ? AppTheme.selectionFill
                      : AppTheme.selectionFill.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
            ),
            child: Row(
              mainAxisAlignment:
                  extended ? MainAxisAlignment.start : MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  color:
                      selected ? AppTheme.primary : AppTheme.onBackgroundMuted,
                  size: 22,
                ),
                if (extended) ...[
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color:
                            selected
                                ? AppTheme.onBackground
                                : AppTheme.onBackgroundMuted,
                        fontSize: 14,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    // Collapsed rail shows icons only, so name them on hover.
    return extended ? item : Tooltip(message: label, child: item);
  }
}
