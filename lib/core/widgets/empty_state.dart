import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';

/// Generic empty-state widget: centered icon, title, subtitle, optional action.
///
/// Covers queue-empty, no-playlists, no-favorites, no-search-results, and
/// empty-playlist states.
class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  /// Optional widget displayed below the subtitle (e.g. a create button).
  final Widget? action;

  /// Diameter of the icon badge. Defaults to 64.
  final double iconSize;

  /// Font size for the [title] text. Defaults to 18.
  final double titleFontSize;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.action,
    this.iconSize = 64,
    this.titleFontSize = 18,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: iconSize * 1.25,
              height: iconSize * 1.25,
              decoration: BoxDecoration(
                color: AppTheme.glassFill,
                shape: BoxShape.circle,
                border: Border.all(color: AppTheme.glassBorder),
              ),
              child: Icon(
                icon,
                color: AppTheme.onBackgroundMuted,
                size: iconSize * 0.55,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppTheme.onBackground,
                fontSize: titleFontSize,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AppTheme.onBackgroundMuted,
                fontSize: 14,
                height: 1.4,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 24), action!],
          ],
        ),
      ),
    );
  }
}
