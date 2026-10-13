import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/widgets/eyebrow.dart';

// ── Section header ──────────────────────────────────────────────────────

/// Small caps section label used across settings screens.
class SettingsSectionHeader extends StatelessWidget {
  final String title;

  const SettingsSectionHeader({super.key, required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 10),
      child: Eyebrow(title),
    );
  }
}

// ── Shared tile pieces ──────────────────────────────────────────────────

/// Rounded surface every settings tile sits on. Tappable when [onTap] is set.
class _TileSurface extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  const _TileSurface({
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
  });

  @override
  Widget build(BuildContext context) {
    final onTap = this.onTap;
    final content = Padding(padding: padding, child: child);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
      child: Material(
        color: AppTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppTheme.radiusMedium),
        clipBehavior: Clip.antiAlias,
        child: onTap == null ? content : InkWell(onTap: onTap, child: content),
      ),
    );
  }
}

/// Leading icon on a tinted rounded square.
class _TileIcon extends StatelessWidget {
  final IconData icon;
  final Color? color;

  const _TileIcon({required this.icon, this.color});

  @override
  Widget build(BuildContext context) {
    final color = this.color ?? AppTheme.onBackgroundMuted;

    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
      ),
      child: Icon(icon, color: color, size: 20),
    );
  }
}

class _TileText extends StatelessWidget {
  final String title;
  final String subtitle;
  final int? subtitleMaxLines;

  const _TileText({
    required this.title,
    required this.subtitle,
    this.subtitleMaxLines,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            color: AppTheme.onBackground,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          subtitle,
          style: const TextStyle(
            color: AppTheme.onBackgroundMuted,
            fontSize: 13,
            height: 1.3,
          ),
          maxLines: subtitleMaxLines,
          overflow: subtitleMaxLines == null ? null : TextOverflow.ellipsis,
        ),
      ],
    );
  }
}

// ── Info tile (non-interactive) ─────────────────────────────────────────

class SettingsInfoTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const SettingsInfoTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return _TileSurface(
      child: Row(
        children: [
          _TileIcon(icon: icon),
          const SizedBox(width: 14),
          Expanded(
            child: _TileText(
              title: title,
              subtitle: subtitle,
              subtitleMaxLines: 2,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Action tile (tappable) ──────────────────────────────────────────────

class SettingsActionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color? iconColor;
  final VoidCallback onTap;
  final bool showChevron;

  const SettingsActionTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.iconColor,
    required this.onTap,
    this.showChevron = true,
  });

  @override
  Widget build(BuildContext context) {
    return _TileSurface(
      onTap: onTap,
      child: Row(
        children: [
          _TileIcon(icon: icon, color: iconColor),
          const SizedBox(width: 14),
          Expanded(
            child: _TileText(
              title: title,
              subtitle: subtitle,
              subtitleMaxLines: 2,
            ),
          ),
          if (showChevron)
            const Icon(
              Icons.chevron_right_rounded,
              color: AppTheme.onBackgroundSubtle,
              size: 22,
            ),
        ],
      ),
    );
  }
}

// ── Switch tile ─────────────────────────────────────────────────────────

class SettingsSwitchTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  const SettingsSwitchTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return _TileSurface(
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
      child: Row(
        children: [
          _TileIcon(icon: icon),
          const SizedBox(width: 14),
          Expanded(child: _TileText(title: title, subtitle: subtitle)),
          const SizedBox(width: 8),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
