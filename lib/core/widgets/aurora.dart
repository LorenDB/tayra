import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';

/// Soft coloured glow on black: one bloom from the top-left in [color] and a
/// fainter one from the bottom-right, shifted toward the cooler neighbouring
/// hue (shifting the other way turns warm album art olive).
///
/// With [topOnly] the second bloom is dropped, for page headers that should
/// fade to pure background further down.
class AuroraPainter extends CustomPainter {
  final Color color;
  final double intensity;
  final bool topOnly;

  const AuroraPainter({
    required this.color,
    this.intensity = 1.0,
    this.topOnly = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final reach = math.max(size.shortestSide, size.longestSide * 0.55);
    final hsl = HSLColor.fromColor(color);
    final echo = hsl.withHue((hsl.hue - 28) % 360).toColor();

    void bloom(Offset center, double radius, Color tint, double alpha) {
      final paint =
          Paint()
            ..shader = ui.Gradient.radial(
              center,
              radius,
              [
                tint.withValues(alpha: alpha),
                tint.withValues(alpha: alpha * 0.32),
                tint.withValues(alpha: 0),
              ],
              const [0.0, 0.5, 1.0],
            );
      canvas.drawRect(bounds, paint);
    }

    bloom(
      Offset(size.width * 0.08, size.height * 0.06),
      reach * 1.1,
      color,
      0.5 * intensity,
    );
    if (topOnly) {
      bloom(
        Offset(size.width * 0.95, size.height * 0.02),
        reach * 0.8,
        echo,
        0.22 * intensity,
      );
    } else {
      bloom(
        Offset(size.width * 0.98, size.height * 0.92),
        reach * 0.9,
        echo,
        0.26 * intensity,
      );
    }
  }

  @override
  bool shouldRepaint(AuroraPainter old) =>
      old.color != color ||
      old.intensity != intensity ||
      old.topOnly != topOnly;
}

/// [AuroraPainter] as a widget that cross-fades when [color] changes.
class AuroraBackground extends StatelessWidget {
  final Color color;
  final double intensity;
  final bool topOnly;

  const AuroraBackground({
    super.key,
    required this.color,
    this.intensity = 1.0,
    this.topOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        child: TweenAnimationBuilder<Color?>(
          tween: ColorTween(end: color),
          duration: const Duration(milliseconds: 600),
          curve: Curves.easeOut,
          builder:
              (context, value, _) => CustomPaint(
                size: Size.infinite,
                painter: AuroraPainter(
                  color: value ?? color,
                  intensity: intensity,
                  topOnly: topOnly,
                ),
              ),
        ),
      ),
    );
  }
}

/// Paints the app background with an [AuroraBackground] behind [child].
///
/// Give the page inside a transparent `Scaffold` so the glow shows through.
/// With [height] set the glow is confined to the top of the page and fades
/// out, so the rest stays pure background.
class AuroraBackdrop extends StatelessWidget {
  final Widget child;
  final Color color;
  final double intensity;
  final double? height;

  const AuroraBackdrop({
    super.key,
    required this.child,
    required this.color,
    this.intensity = 1.0,
    this.height,
  });

  @override
  Widget build(BuildContext context) {
    final height = this.height;
    final Widget glow;
    if (height == null) {
      glow = Positioned.fill(
        child: AuroraBackground(color: color, intensity: intensity),
      );
    } else {
      glow = Positioned(
        top: 0,
        left: 0,
        right: 0,
        height: height,
        // Fade toward the bottom so the glow never ends on a hard edge.
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback:
              (bounds) => const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Colors.white, Colors.transparent],
                stops: [0.0, 0.45, 1.0],
              ).createShader(bounds),
          child: AuroraBackground(
            color: color,
            intensity: intensity,
            topOnly: true,
          ),
        ),
      );
    }

    return ColoredBox(
      color: AppTheme.background,
      child: Stack(children: [glow, Positioned.fill(child: child)]),
    );
  }
}
