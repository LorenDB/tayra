import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';

/// Translucent panel with a hairline edge, for content that sits on top of a
/// glow or artwork-tinted background.
class GlassPanel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final VoidCallback? onTap;

  const GlassPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.borderRadius = AppTheme.radiusLarge,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(borderRadius);
    final onTap = this.onTap;

    return Material(
      color: AppTheme.glassFill,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: AppTheme.glassBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child:
          onTap == null
              ? Padding(padding: padding, child: child)
              : InkWell(
                onTap: onTap,
                child: Padding(padding: padding, child: child),
              ),
    );
  }
}
