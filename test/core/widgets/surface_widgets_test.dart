import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/theme/palette_provider.dart';
import 'package:tayra/core/widgets/aurora.dart';
import 'package:tayra/core/widgets/eyebrow.dart';
import 'package:tayra/core/widgets/glass_panel.dart';

Widget _host(Widget child) =>
    MaterialApp(home: Scaffold(body: Center(child: child)));

void main() {
  group('Eyebrow', () {
    testWidgets('upper-cases its text', (tester) async {
      await tester.pumpWidget(_host(const Eyebrow('This week')));

      expect(find.text('THIS WEEK'), findsOneWidget);
    });

    testWidgets('lifts a dark accent until it is legible on black', (
      tester,
    ) async {
      const darkBlue = Color(0xFF0000AA);
      await tester.pumpWidget(
        _host(const Eyebrow('Top track', color: darkBlue)),
      );

      final color = tester.widget<Text>(find.byType(Text)).style?.color;
      expect(color, isNot(darkBlue));
      expect(contrastOnBlack(color!), greaterThanOrEqualTo(4.5));
    });
  });

  group('GlassPanel', () {
    testWidgets('is inert without onTap and tappable with it', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        _host(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const GlassPanel(child: Text('static')),
              GlassPanel(onTap: () => taps++, child: const Text('action')),
            ],
          ),
        ),
      );

      expect(
        find.ancestor(of: find.text('static'), matching: find.byType(InkWell)),
        findsNothing,
      );
      await tester.tap(find.text('action'));
      expect(taps, 1);
    });
  });

  group('AuroraBackdrop', () {
    testWidgets('paints the app background and keeps the page on top', (
      tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: AuroraBackdrop(
            color: AppTheme.primary,
            height: 300,
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: Center(
                child: TextButton(
                  onPressed: () => taps++,
                  child: const Text('Page'),
                ),
              ),
            ),
          ),
        ),
      );

      final box = tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.byType(AuroraBackdrop),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(box.color, AppTheme.background);
      // The glow must not swallow input meant for the page.
      await tester.tap(find.text('Page'));
      expect(taps, 1);
    });

    test('repaints only when its inputs change', () {
      const painter = AuroraPainter(color: AppTheme.primary);

      expect(
        painter.shouldRepaint(const AuroraPainter(color: AppTheme.primary)),
        isFalse,
      );
      expect(
        painter.shouldRepaint(const AuroraPainter(color: AppTheme.violet)),
        isTrue,
      );
      expect(
        painter.shouldRepaint(
          const AuroraPainter(color: AppTheme.primary, topOnly: true),
        ),
        isTrue,
      );
    });
  });
}
