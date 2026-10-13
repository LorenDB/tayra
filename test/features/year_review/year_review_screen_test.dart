import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/theme/palette_provider.dart';
import 'package:tayra/features/year_review/listen_history_provider.dart';
import 'package:tayra/features/year_review/listen_history_service.dart';
import 'package:tayra/features/year_review/year_review_screen.dart';

// ── Fixtures ────────────────────────────────────────────────────────────

/// A finished leap year, so per-day figures don't depend on today's date:
/// 7,320 listens / 366 days = 20 a day.
YearReviewStats _stats() {
  const topTracks = [
    TopItem(name: 'Song A', subtitle: 'Artist A', count: 140),
    TopItem(name: 'Song B', subtitle: 'Artist B', count: 90),
  ];
  const topArtists = [
    TopItem(name: 'Artist A', count: 900),
    TopItem(name: 'Artist B', count: 400),
  ];
  const topAlbums = [
    TopItem(
      name: 'Album A',
      subtitle: 'Artist A',
      count: 420,
      totalListens: 420,
      albumTrackCount: 10,
    ),
    TopItem(name: 'Album B', subtitle: 'Artist B', count: 200),
  ];

  return YearReviewStats(
    year: 2024,
    totalListens: 7320,
    totalSeconds: 100 * 3600 + 5 * 60,
    uniqueTracks: 1200,
    uniqueArtists: 80,
    uniqueAlbums: 150,
    topTracks: topTracks,
    topArtists: topArtists,
    topAlbums: topAlbums,
    monthlyBreakdown: [
      for (int month = 1; month <= 12; month++)
        MonthlyListens(
          month: month,
          count: month == 3 ? 1500 : 500,
          totalSeconds: 0,
        ),
    ],
    topTrack: topTracks.first,
    topArtist: topArtists.first,
    topAlbum: topAlbums.first,
    deviceStats: const [
      DeviceStat(
        deviceId: 'a',
        listenCount: 5000,
        totalSeconds: 0,
        displayNameOverride: 'Phone',
      ),
      DeviceStat(
        deviceId: 'b',
        listenCount: 2320,
        totalSeconds: 0,
        displayNameOverride: 'Desktop',
      ),
    ],
  );
}

const _emptyStats = YearReviewStats(
  year: 2024,
  totalListens: 0,
  totalSeconds: 0,
  uniqueTracks: 0,
  uniqueArtists: 0,
  uniqueAlbums: 0,
  topTracks: [],
  topArtists: [],
  topAlbums: [],
  monthlyBreakdown: [],
);

/// Keeps the screen's "dismiss the banner" call off SharedPreferences and
/// the listen-count lookup the real notifier does in late December.
class _FakeBannerNotifier extends YearReviewBannerNotifier {
  @override
  bool build() => false;

  @override
  Future<void> dismiss() async {}
}

Widget _app(YearReviewStats stats, {bool startInStory = false}) {
  return ProviderScope(
    overrides: [
      yearReviewProvider.overrideWith((ref, year) async => stats),
      paletteColorsProvider.overrideWith((ref, key) async => AppTheme.primary),
      yearReviewBannerVisibleProvider.overrideWith(_FakeBannerNotifier.new),
    ],
    child: MaterialApp(
      home: YearReviewScreen(year: stats.year, startInStory: startInStory),
    ),
  );
}

/// The story has perpetual animations, so advance time instead of settling.
Future<void> _advance(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 1500));
}

void _useScreen(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

// ── Tests ───────────────────────────────────────────────────────────────

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('YearReviewScreen details', () {
    testWidgets('shows totals, podium and ranked lists', (tester) async {
      _useScreen(tester, const Size(412, 2400));
      await tester.pumpWidget(_app(_stats()));
      await _advance(tester);

      expect(find.text('7,320'), findsOneWidget);
      expect(find.text('1,200'), findsOneWidget);
      expect(find.text('100 hr 5 min of listening'), findsOneWidget);
      expect(find.text('#1 TRACK'), findsOneWidget);
      expect(find.text('#1 ARTIST'), findsOneWidget);
      expect(find.text('#1 ALBUM'), findsOneWidget);
      expect(find.text('Month by Month'), findsOneWidget);
      expect(find.text('Your Devices'), findsOneWidget);
      expect(find.text('Top Tracks'), findsOneWidget);
      expect(find.text('Create Playlist'), findsOneWidget);
    });

    testWidgets('shows the empty state when there are no listens', (
      tester,
    ) async {
      await tester.pumpWidget(_app(_emptyStats));
      await _advance(tester);

      expect(find.text('No listening data for 2024'), findsOneWidget);
      expect(find.text('Story'), findsNothing);
    });
  });

  group('YearReviewScreen story', () {
    testWidgets('tapping the right side advances, the left edge goes back', (
      tester,
    ) async {
      _useScreen(tester, const Size(412, 892));
      await tester.pumpWidget(_app(_stats(), startInStory: true));
      await _advance(tester);
      expect(find.text('Your year in music.'), findsOneWidget);

      await tester.tapAt(const Offset(330, 600));
      await _advance(tester);
      expect(find.text('TOTAL LISTENS'), findsOneWidget);
      expect(find.text('7,320'), findsOneWidget);
      expect(find.text('About 20 a day'), findsOneWidget);

      await tester.tapAt(const Offset(20, 600));
      await _advance(tester);
      expect(find.text('Your year in music.'), findsOneWidget);
    });

    testWidgets('arrow keys step through the pages', (tester) async {
      _useScreen(tester, const Size(412, 892));
      await tester.pumpWidget(_app(_stats(), startInStory: true));
      await _advance(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _advance(tester);
      expect(find.text('TOTAL LISTENS'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _advance(tester);
      expect(find.text('TIME LISTENED'), findsOneWidget);
      expect(find.text('hours and 5 min of music'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await _advance(tester);
      expect(find.text('TOTAL LISTENS'), findsOneWidget);
    });

    testWidgets('the last page hands over to the details view', (tester) async {
      _useScreen(tester, const Size(412, 892));
      await tester.pumpWidget(_app(_stats(), startInStory: true));
      await _advance(tester);

      final viewAll = find.text('View all stats');
      for (int i = 0; i < 15 && viewAll.evaluate().isEmpty; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await _advance(tester);
      }
      expect(viewAll, findsOneWidget);
      expect(find.text('Your 2024 at a glance'), findsOneWidget);

      // The page-wide tap handler must not swallow the button.
      await tester.tap(viewAll);
      await _advance(tester);
      expect(find.text('Month by Month'), findsOneWidget);
      expect(viewAll, findsNothing);
    });

    testWidgets('every page fits a small screen without overflowing', (
      tester,
    ) async {
      _useScreen(tester, const Size(320, 480));
      await tester.pumpWidget(_app(_stats(), startInStory: true));
      await _advance(tester);

      for (int i = 0; i < 15; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await _advance(tester);
      }
      expect(find.text('View all stats'), findsOneWidget);

      await tester.tap(find.text('Details'));
      await _advance(tester);
      expect(find.text('100 hr 5 min of listening'), findsOneWidget);

      // The list is lazy, so scroll to lay out every section.
      await tester.scrollUntilVisible(
        find.text('Top Albums'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
    });
  });
}
