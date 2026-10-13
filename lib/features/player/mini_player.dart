import 'package:tayra/core/analytics/analytics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:tayra/core/easter_eggs/super_sonic_aura.dart';
import 'package:tayra/core/easter_eggs/super_sonic_ids.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/theme/palette_provider.dart';
import 'package:tayra/core/widgets/cover_art.dart';
import 'package:tayra/features/player/play_control_button.dart';
import 'package:tayra/features/player/player_provider.dart';

/// Persistent mini-player bar shown above the bottom nav.
class MiniPlayer extends ConsumerWidget {
  /// Called when the user taps or swipes up on the mini-player.
  /// If null, defaults to pushing the `/now-playing` route.
  final VoidCallback? onTap;

  const MiniPlayer({super.key, this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Select only the fields that affect the track row. The play control
    // watches loading itself, and progress is a child widget, so position
    // ticks don't rebuild the bar.
    // The position only matters as "far enough in to restart the track", so
    // select that fact rather than the second counter (which would rebuild
    // the bar every second).
    final (track, hasNext, hasPrevious, pastRestartPoint) = ref.watch(
      playerProvider.select(
        (s) => (
          s.currentTrack,
          s.hasNext,
          s.hasPrevious,
          s.position.inSeconds > 3,
        ),
      ),
    );

    if (track == null) return const SizedBox.shrink();
    final canSkipPrevious = hasPrevious || pastRestartPoint;

    final imageUrl = track.coverUrl;
    final paletteAsync = ref.watch(
      paletteColorsProvider(encodePaletteKey(imageUrl, null)),
    );
    final accentColor = paletteAsync.maybeWhen(
      data: (color) => color,
      orElse: () => AppTheme.primary,
    );
    final gradientSecondColor = AppTheme.gradientSecondColor(
      accentColor,
      paletteAsync,
    );
    final superSonicActive = isSuperSonicMusic(track.mbid);

    return GestureDetector(
      onTap: () => onTap != null ? onTap!() : context.push('/now-playing'),
      onVerticalDragEnd: (details) {
        if (details.primaryVelocity != null &&
            details.primaryVelocity! < -200) {
          onTap != null ? onTap!() : context.push('/now-playing');
        }
      },
      onHorizontalDragEnd: (details) {
        final v = details.primaryVelocity ?? 0;
        // Require a reasonably quick swipe to avoid accidental skips.
        if (v.abs() < 300) return;
        if (v > 0) {
          if (!canSkipPrevious) return;
          HapticFeedback.lightImpact();
          Analytics.track('swipe_to_skip', {
            'direction': 'previous',
            'source': 'mini_player',
          });
          ref.read(playerProvider.notifier).skipPrevious();
        } else {
          if (!hasNext) return;
          HapticFeedback.lightImpact();
          Analytics.track('swipe_to_skip', {
            'direction': 'next',
            'source': 'mini_player',
          });
          ref.read(playerProvider.notifier).skipNext();
        }
      },
      // Floating card tinted by the artwork, with the progress line along
      // its bottom edge.
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
        child: Container(
          height: 60,
          decoration: BoxDecoration(
            color: Color.alphaBlend(
              accentColor.withValues(alpha: 0.22),
              AppTheme.surfaceContainerHigh,
            ),
            borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
          ),
          child: Column(
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 8, right: 6),
                  child: Row(
                    children: [
                      // Album art
                      SuperSonicAura(
                        active: superSonicActive,
                        glowPadding: superSonicActive ? 5 : 0,
                        artRadius: 8,
                        canvasOverflow: 18,
                        child: CoverArtWidget(
                          imageUrl: track.coverUrl,
                          size: 44,
                          borderRadius: 8,
                        ),
                      ),
                      const SizedBox(width: 12),
                      // Track info
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              track.title,
                              style: const TextStyle(
                                color: AppTheme.onBackground,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              track.artistName,
                              style: const TextStyle(
                                color: AppTheme.onBackgroundMuted,
                                fontSize: 12,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      // Controls
                      IconButton(
                        icon: const Icon(Icons.skip_previous_rounded, size: 28),
                        color:
                            canSkipPrevious
                                ? AppTheme.onBackground
                                : AppTheme.onBackgroundSubtle,
                        tooltip: 'Previous',
                        onPressed:
                            canSkipPrevious
                                ? () =>
                                    ref
                                        .read(playerProvider.notifier)
                                        .skipPrevious()
                                : null,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 36),
                      ),
                      const PlaybackPlayButton(
                        variant: PlaybackPlayButtonVariant.mini,
                      ),
                      IconButton(
                        icon: const Icon(Icons.skip_next_rounded, size: 28),
                        color:
                            hasNext
                                ? AppTheme.onBackground
                                : AppTheme.onBackgroundSubtle,
                        tooltip: 'Next',
                        onPressed:
                            hasNext
                                ? () =>
                                    ref.read(playerProvider.notifier).skipNext()
                                : null,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 36),
                      ),
                    ],
                  ),
                ),
              ),
              // Progress bar in its own widget — updates 5x/sec without
              // rebuilding the track-info and controls above.
              // Clip only the bar to the card's corners; clipping the whole
              // card would cut off the art's aura.
              ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(AppTheme.radiusMedium),
                ),
                child: _MiniPlayerProgressBar(
                  accentColor: accentColor,
                  gradientSecondColor: gradientSecondColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Progress bar ────────────────────────────────────────────────────────────

class _MiniPlayerProgressBar extends ConsumerWidget {
  final Color accentColor;
  final Color gradientSecondColor;

  const _MiniPlayerProgressBar({
    required this.accentColor,
    required this.gradientSecondColor,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(playerProvider.select((s) => s.progress));

    return LayoutBuilder(
      builder: (context, constraints) {
        const barHeight = 3.0;
        final filledWidth = constraints.maxWidth * progress.clamp(0.0, 1.0);
        return SizedBox(
          height: barHeight,
          width: constraints.maxWidth,
          child: Stack(
            children: [
              Container(height: barHeight, color: AppTheme.glassFillStrong),
              Container(
                height: barHeight,
                width: filledWidth,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [accentColor, gradientSecondColor],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
