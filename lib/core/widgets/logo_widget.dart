import 'package:flutter/material.dart';

class LogoWidget extends StatelessWidget {
  final double size;
  final double borderRadius;

  const LogoWidget({super.key, this.size = 80, this.borderRadius = 20});

  /// Full tile: the head with the body sweeping in from the corner.
  static const tileAsset = 'assets/tayra.png';

  /// Tighter crop on the head, which stays legible when the logo is tiny.
  static const smallAsset = 'assets/tayra-small.png';

  /// Largest logical size that still gets [smallAsset].
  static const smallSizeThreshold = 32.0;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: Image.asset(
        size <= smallSizeThreshold ? smallAsset : tileAsset,
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, error, stackTrace) {
          return Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(borderRadius),
              color: Theme.of(context).colorScheme.primaryContainer,
            ),
            child: Icon(
              Icons.music_note_rounded,
              color: Theme.of(context).colorScheme.onPrimaryContainer,
              size: size * 0.5,
            ),
          );
        },
      ),
    );
  }
}
