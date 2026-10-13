import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tayra/features/player/player_provider.dart';

/// audio_service resolves [androidNotificationIconResource] with
/// `Resources.getIdentifier` at runtime, so nothing at build time notices when
/// the drawable is renamed, missing for a density, or stripped by the resource
/// shrinker. These checks stand in for that.
void main() {
  const resDir = 'android/app/src/main/res';

  final parts = androidNotificationIconResource.split('/');
  final type = parts.first;
  final name = parts.last;

  test('the notification icon is a drawable, not the launcher icon', () {
    expect(parts, hasLength(2));
    expect(type, 'drawable');
    expect(name, isNot(contains('ic_launcher')));
  });

  test('the drawable exists for every density', () {
    for (final density in ['mdpi', 'hdpi', 'xhdpi', 'xxhdpi', 'xxxhdpi']) {
      final file = File('$resDir/$type-$density/$name.png');
      expect(file.existsSync(), isTrue, reason: '${file.path} is missing');
    }
  });

  test('the drawable is kept by the resource shrinker', () {
    final keep = File('$resDir/raw/keep.xml').readAsStringSync();
    expect(keep, contains('@$type/$name'));
  });
}
