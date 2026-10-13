import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/theme/palette_provider.dart';

/// Small spaced-out caps label that introduces a page, card or section.
///
/// [color] is lifted to a text-safe lightness, so dark album accents can be
/// passed straight in.
class Eyebrow extends StatelessWidget {
  final String text;
  final Color color;

  const Eyebrow(
    this.text, {
    super.key,
    this.color = AppTheme.onBackgroundMuted,
  });

  @override
  Widget build(BuildContext context) {
    return Text(
      text.toUpperCase(),
      style: TextStyle(
        color: lightenForText(color),
        fontSize: 12,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.6,
      ),
    );
  }
}
