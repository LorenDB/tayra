import 'package:flutter/material.dart';
import 'package:tayra/core/theme/app_theme.dart';

/// Title used above content sections (home carousels, search result groups).
///
/// Not the same as [SettingsSectionHeader] (small caps label).
class ContentSectionHeader extends StatelessWidget {
  final String title;
  final double fontSize;
  final EdgeInsetsGeometry padding;

  /// Optional action shown at the end of the row (e.g. "See all").
  final Widget? trailing;

  const ContentSectionHeader({
    super.key,
    required this.title,
    this.fontSize = 22,
    this.padding = const EdgeInsets.symmetric(horizontal: 20),
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final trailing = this.trailing;
    final text = Text(
      title,
      style: AppTheme.sectionTitle.copyWith(fontSize: fontSize),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );

    return Padding(
      padding: padding,
      child:
          trailing == null
              ? text
              : Row(children: [Expanded(child: text), trailing]),
    );
  }
}
