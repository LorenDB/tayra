import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tayra/core/widgets/logo_widget.dart';

Widget _host(Widget child) =>
    MaterialApp(home: Scaffold(body: Center(child: child)));

String _assetOf(WidgetTester tester) {
  final image = tester.widget<Image>(find.byType(Image));
  return (image.image as AssetImage).assetName;
}

void main() {
  group('LogoWidget', () {
    testWidgets('uses the full tile at ordinary sizes', (tester) async {
      await tester.pumpWidget(_host(const LogoWidget(size: 80)));

      expect(_assetOf(tester), LogoWidget.tileAsset);
    });

    testWidgets('switches to the head crop when it is tiny', (tester) async {
      await tester.pumpWidget(
        _host(const LogoWidget(size: 30, borderRadius: 9)),
      );

      expect(_assetOf(tester), LogoWidget.smallAsset);
    });

    testWidgets('keeps the full tile just above the threshold', (tester) async {
      await tester.pumpWidget(
        _host(const LogoWidget(size: LogoWidget.smallSizeThreshold + 1)),
      );

      expect(_assetOf(tester), LogoWidget.tileAsset);
    });

    test('both assets exist and are bundled', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      for (final asset in [LogoWidget.tileAsset, LogoWidget.smallAsset]) {
        expect(File(asset).existsSync(), isTrue, reason: '$asset is missing');
        expect(pubspec, contains('- $asset\n'), reason: '$asset not bundled');
      }
    });
  });
}
