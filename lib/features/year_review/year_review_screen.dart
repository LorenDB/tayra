import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:tayra/core/router/navigation_utils.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/widgets/app_refresh_indicator.dart';
import 'package:tayra/core/widgets/aurora.dart';
import 'package:tayra/core/widgets/eyebrow.dart';
import 'package:tayra/core/widgets/glass_panel.dart';
import 'package:tayra/core/theme/palette_provider.dart';
import 'package:tayra/core/widgets/cover_art.dart';
import 'package:tayra/features/year_review/listen_history_provider.dart';
import 'package:tayra/features/year_review/listen_history_service.dart';
import 'package:tayra/core/api/cached_api_repository.dart';
import 'package:tayra/core/analytics/analytics.dart';

// ── Layout constants ────────────────────────────────────────────────────

/// Story pages read like a phone screen even in a wide window.
const double _storyMaxWidth = 460;

/// Details and the year picker stop growing past this on desktop.
const double _detailsMaxWidth = 760;

// ── Formatting helpers ──────────────────────────────────────────────────

const _monthNames = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

const _fullMonthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

final _numberFormat = NumberFormat.decimalPattern();

String _fmt(num value) => _numberFormat.format(value);

String _plays(int count) => '${_fmt(count)} ${count == 1 ? 'play' : 'plays'}';

/// Days the review covers: the whole year, or the year so far when it is
/// still running, so per-day averages are not diluted by future months.
int _daysCovered(int year) {
  final now = DateTime.now();
  if (year == now.year) {
    final today = DateTime.utc(now.year, now.month, now.day);
    return today.difference(DateTime.utc(year)).inDays + 1;
  }
  return DateTime.utc(year + 1).difference(DateTime.utc(year)).inDays;
}

/// Monthly listen counts as a fixed January–December list.
List<int> _monthCounts(List<MonthlyListens> monthly) {
  final counts = List<int>.filled(12, 0);
  for (final m in monthly) {
    if (m.month >= 1 && m.month <= 12) counts[m.month - 1] = m.count;
  }
  return counts;
}

// ── Text styles ─────────────────────────────────────────────────────────

const _displayStyle = TextStyle(
  color: AppTheme.onBackground,
  fontSize: 96,
  fontWeight: FontWeight.w800,
  letterSpacing: -4,
  height: 1.0,
  fontFeatures: [FontFeature.tabularFigures()],
);

const _headlineStyle = TextStyle(
  color: AppTheme.onBackground,
  fontSize: 26,
  fontWeight: FontWeight.w700,
  letterSpacing: -0.5,
  height: 1.2,
);

const _bodyStyle = TextStyle(
  color: AppTheme.onBackgroundMuted,
  fontSize: 16,
  height: 1.4,
);

const _yearGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [AppTheme.onBackground, AppTheme.primaryLight, AppTheme.secondary],
  stops: [0.0, 0.55, 1.0],
);

// ── Year Review Screen ──────────────────────────────────────────────────

class YearReviewScreen extends ConsumerStatefulWidget {
  final int year;
  final bool startInStory;

  const YearReviewScreen({
    super.key,
    required this.year,
    this.startInStory = false,
  });

  @override
  ConsumerState<YearReviewScreen> createState() => _YearReviewScreenState();
}

class _YearReviewScreenState extends ConsumerState<YearReviewScreen> {
  @override
  void initState() {
    super.initState();
    // Ensure the Year Review banner is recorded as dismissed when the
    // user opens the review screen from anywhere. This mirrors the banner
    // tap behaviour and prevents the banner from reappearing for the
    // current calendar year after viewing the review.
    Future.microtask(() async {
      try {
        await ref.read(yearReviewBannerVisibleProvider.notifier).dismiss();
      } catch (_) {}
    });
  }

  Future<void> _refresh() async {
    ref.invalidate(yearReviewProvider(widget.year));
    await ref.read(yearReviewProvider(widget.year).future);
  }

  /// Wraps a non-scrolling state so pull-to-refresh still works on it.
  Widget _refreshable(Widget child) {
    return AppRefreshIndicator(
      onRefresh: _refresh,
      child: LayoutBuilder(
        builder:
            (context, constraints) => SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: SizedBox(height: constraints.maxHeight, child: child),
            ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final statsAsync = ref.watch(yearReviewProvider(widget.year));

    return Scaffold(
      backgroundColor: AppTheme.background,
      body: statsAsync.when(
        loading:
            () => _PlainState(
              title: '${widget.year}',
              child: const CircularProgressIndicator(color: AppTheme.primary),
            ),
        error:
            (error, stack) => _refreshable(
              _PlainState(
                title: '${widget.year}',
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline,
                      color: AppTheme.error,
                      size: 48,
                    ),
                    const SizedBox(height: 16),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        // Surface the actual error message to help debugging.
                        error.toString(),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: AppTheme.onBackgroundMuted,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextButton(onPressed: _refresh, child: const Text('Retry')),
                  ],
                ),
              ),
            ),
        data: (stats) {
          if (stats.isEmpty) {
            return _refreshable(
              _PlainState(
                title: '${widget.year}',
                child: _EmptyMessage(
                  title: 'No listening data for ${widget.year}',
                ),
              ),
            );
          }
          return AppRefreshIndicator(
            onRefresh: _refresh,
            child: _ReviewContent(
              stats: stats,
              startInStory: widget.startInStory,
            ),
          );
        },
      ),
    );
  }
}

// ── Plain states (loading / error / empty) ──────────────────────────────

class _PlainState extends StatelessWidget {
  final String title;
  final Widget child;

  const _PlainState({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _AppBarRow(title: title),
          Expanded(child: Center(child: child)),
        ],
      ),
    );
  }
}

class _EmptyMessage extends StatelessWidget {
  final String title;

  const _EmptyMessage({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.music_off_rounded,
            color: AppTheme.onBackgroundSubtle,
            size: 64,
          ),
          const SizedBox(height: 16),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: AppTheme.onBackgroundMuted,
              fontSize: 18,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Start playing music to build your year in review.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppTheme.onBackgroundSubtle, fontSize: 14),
          ),
        ],
      ),
    );
  }
}

// ── App bar row ─────────────────────────────────────────────────────────

class _AppBarRow extends StatelessWidget {
  final String title;

  const _AppBarRow({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 16, 0),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            color: AppTheme.onBackground,
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => popPage(context),
          ),
          const SizedBox(width: 4),
          Text(
            title,
            style: const TextStyle(
              color: AppTheme.onBackground,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Shared visual primitives ────────────────────────────────────────────

/// Rising sparks overlay (`magic_sparks.frag`), painted additively over
/// whatever is behind it. Renders nothing if the shader fails to load.
class _SparkField extends StatefulWidget {
  const _SparkField();

  @override
  State<_SparkField> createState() => _SparkFieldState();
}

class _SparkFieldState extends State<_SparkField>
    with SingleTickerProviderStateMixin {
  ui.FragmentShader? _shader;
  late final Ticker _ticker;
  // Drive the shader without setState so only the paint layer is dirtied.
  final ValueNotifier<double> _elapsedSeconds = ValueNotifier(0.0);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      _elapsedSeconds.value = elapsed.inMicroseconds / 1e6;
    });
    _loadShader();
  }

  Future<void> _loadShader() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'assets/shaders/magic_sparks.frag',
      );
      if (mounted) setState(() => _shader = program.fragmentShader());
    } catch (e) {
      debugPrint('Error loading shader: $e');
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _elapsedSeconds.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader == null) return const SizedBox.shrink();

    final still = MediaQuery.disableAnimationsOf(context);
    if (still && _ticker.isActive) _ticker.stop();
    if (!still && !_ticker.isActive) _ticker.start();

    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _SparkPainter(shader: shader, time: _elapsedSeconds),
        ),
      ),
    );
  }
}

class _SparkPainter extends CustomPainter {
  final ui.FragmentShader shader;
  final ValueNotifier<double> time;

  _SparkPainter({required this.shader, required this.time})
    : super(repaint: time);

  @override
  void paint(Canvas canvas, Size size) {
    // Uniforms must match the order declared in magic_sparks.frag:
    //   0: uTime, 1,2: uResolution
    shader
      ..setFloat(0, time.value)
      ..setFloat(1, size.width)
      ..setFloat(2, size.height);
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = shader
        ..blendMode = BlendMode.plus,
    );
  }

  @override
  bool shouldRepaint(_SparkPainter old) => old.shader != shader;
}

class _GradientText extends StatelessWidget {
  final String text;
  final TextStyle style;

  const _GradientText(this.text, {required this.style});

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback:
          (bounds) => _yearGradient.createShader(Offset.zero & bounds.size),
      child: Text(text, style: style.copyWith(color: AppTheme.onBackground)),
    );
  }
}

class _Pill extends StatelessWidget {
  final String text;
  final Color color;

  const _Pill(this.text, {required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(100),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: lightenForText(color),
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

// ── Review content (Story + Details) ────────────────────────────────────

class _ReviewContent extends StatefulWidget {
  final YearReviewStats stats;
  final bool startInStory;

  const _ReviewContent({required this.stats, this.startInStory = false});

  @override
  State<_ReviewContent> createState() => _ReviewContentState();
}

class _ReviewContentState extends State<_ReviewContent> {
  late bool _isStoryMode = widget.startInStory;

  void _setStoryMode(bool value) {
    if (_isStoryMode == value) return;
    setState(() => _isStoryMode = value);
  }

  @override
  Widget build(BuildContext context) {
    final topBar = _ReviewTopBar(
      year: widget.stats.year,
      isStoryMode: _isStoryMode,
      onStoryTap: () => _setStoryMode(true),
      onDetailsTap: () => _setStoryMode(false),
    );

    if (_isStoryMode) {
      return _StoryView(
        stats: widget.stats,
        topBar: topBar,
        onViewAll: () => _setStoryMode(false),
      );
    }

    return SafeArea(
      child: Column(
        children: [topBar, Expanded(child: _DetailsView(stats: widget.stats))],
      ),
    );
  }
}

// ── Top bar (back + Story / Details toggle) ─────────────────────────────

class _ReviewTopBar extends StatelessWidget {
  final int year;
  final bool isStoryMode;
  final VoidCallback onStoryTap;
  final VoidCallback onDetailsTap;

  const _ReviewTopBar({
    required this.year,
    required this.isStoryMode,
    required this.onStoryTap,
    required this.onDetailsTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 20, 8),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            color: AppTheme.onBackground,
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => popPage(context),
          ),
          const SizedBox(width: 4),
          // Shrinks instead of overflowing on narrow screens / large text.
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: AppTheme.onBackground.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(100),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ModeChip(
                        label: 'Story',
                        icon: Icons.auto_awesome_rounded,
                        selected: isStoryMode,
                        onTap: onStoryTap,
                      ),
                      _ModeChip(
                        label: 'Details',
                        icon: Icons.list_alt_rounded,
                        selected: !isStoryMode,
                        onTap: onDetailsTap,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            '$year',
            style: const TextStyle(
              color: AppTheme.onBackgroundMuted,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _ModeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final foreground =
        selected ? AppTheme.background : AppTheme.onBackgroundMuted;

    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            color:
                selected
                    ? AppTheme.onBackground
                    : AppTheme.onBackground.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(100),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: foreground),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: foreground,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Story view ──────────────────────────────────────────────────────────

/// One page of the story and the glow colour that sits behind it.
class _StorySlide {
  final Color accent;
  final Widget page;

  const _StorySlide({required this.accent, required this.page});
}

class _StoryView extends ConsumerStatefulWidget {
  final YearReviewStats stats;
  final Widget topBar;
  final VoidCallback onViewAll;

  const _StoryView({
    required this.stats,
    required this.topBar,
    required this.onViewAll,
  });

  @override
  ConsumerState<_StoryView> createState() => _StoryViewState();
}

class _StoryViewState extends ConsumerState<_StoryView> {
  final PageController _pageController = PageController();
  int _currentPage = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _step(int delta, int pageCount) {
    final target = _currentPage + delta;
    if (target < 0 || target >= pageCount) return;
    _pageController.animateToPage(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  /// Album-art accent for a spotlight page. Falls back to a theme colour
  /// when there is no art or dynamic accents are turned off.
  Color _accentFor(TopItem? item, Color fallback) {
    final coverUrl = item?.coverUrl;
    if (coverUrl == null || coverUrl.isEmpty) return fallback;
    final color = ref
        .watch(paletteColorsProvider(encodePaletteKey(coverUrl, null)))
        .maybeWhen(data: (color) => color, orElse: () => fallback);
    return color == AppTheme.primary ? fallback : color;
  }

  List<_StorySlide> _buildSlides() {
    final s = widget.stats;
    final topTrack = s.topTrack;
    final topArtist = s.topArtist;
    final topAlbum = s.topAlbum;
    final trackAccent = _accentFor(topTrack, AppTheme.primary);
    final artistAccent = _accentFor(topArtist, AppTheme.secondary);
    final albumAccent = _accentFor(topAlbum, AppTheme.favorite);
    final hasPeak = _monthCounts(s.monthlyBreakdown).any((c) => c > 0);

    return [
      _StorySlide(
        accent: AppTheme.violet,
        page: _StoryWelcomePage(year: s.year),
      ),
      _StorySlide(
        accent: AppTheme.primary,
        page: _StoryListensPage(stats: s, accent: AppTheme.primary),
      ),
      _StorySlide(
        accent: AppTheme.secondary,
        page: _StoryTimePage(stats: s, accent: AppTheme.secondary),
      ),
      _StorySlide(
        accent: AppTheme.violet,
        page: _StoryVarietyPage(stats: s, accent: AppTheme.violet),
      ),
      if (topTrack != null)
        _StorySlide(
          accent: trackAccent,
          page: _StorySpotlightPage(
            item: topTrack,
            label: 'Your #1 track',
            icon: Icons.music_note_rounded,
            accent: trackAccent,
          ),
        ),
      if (topArtist != null)
        _StorySlide(
          accent: artistAccent,
          page: _StorySpotlightPage(
            item: topArtist,
            label: 'Your #1 artist',
            icon: Icons.person_rounded,
            accent: artistAccent,
            circular: true,
          ),
        ),
      if (topAlbum != null)
        _StorySlide(
          accent: albumAccent,
          page: _StorySpotlightPage(
            item: topAlbum,
            label: 'Your #1 album',
            icon: Icons.album_rounded,
            accent: albumAccent,
            isAlbum: true,
          ),
        ),
      if (hasPeak)
        _StorySlide(
          accent: AppTheme.favorite,
          page: _StoryPeakMonthPage(stats: s, accent: AppTheme.favorite),
        ),
      if (s.deviceStats.length > 1)
        _StorySlide(
          accent: AppTheme.secondary,
          page: _StoryDevicesPage(stats: s, accent: AppTheme.secondary),
        ),
      _StorySlide(
        accent: AppTheme.primary,
        page: _StoryHabitsPage(stats: s, accent: AppTheme.primary),
      ),
      _StorySlide(
        accent: AppTheme.violet,
        page: _StoryWrapPage(
          stats: s,
          accent: AppTheme.violet,
          onViewAll: widget.onViewAll,
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final slides = _buildSlides();
    final pageCount = slides.length;
    final current = _currentPage.clamp(0, pageCount - 1);
    final showArrows = MediaQuery.sizeOf(context).width >= _storyMaxWidth + 200;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowRight):
            () => _step(1, pageCount),
        const SingleActivator(LogicalKeyboardKey.arrowLeft):
            () => _step(-1, pageCount),
        const SingleActivator(LogicalKeyboardKey.space):
            () => _step(1, pageCount),
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          children: [
            // Glow follows the current page and cross-fades between them.
            Positioned.fill(
              child: AuroraBackground(color: slides[current].accent),
            ),
            SafeArea(
              child: Column(
                children: [
                  widget.topBar,
                  _StoryProgress(currentPage: current, pageCount: pageCount),
                  Expanded(
                    child: Stack(
                      children: [
                        LayoutBuilder(
                          builder: (context, constraints) {
                            // Tap the right side to go on, the left edge to
                            // go back. Buttons inside a page win the tap.
                            return GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapUp: (details) {
                                final goBack =
                                    details.localPosition.dx <
                                    constraints.maxWidth * 0.3;
                                _step(goBack ? -1 : 1, pageCount);
                              },
                              child: PageView.builder(
                                controller: _pageController,
                                itemCount: pageCount,
                                onPageChanged:
                                    (page) =>
                                        setState(() => _currentPage = page),
                                itemBuilder:
                                    (context, index) => slides[index].page,
                              ),
                            );
                          },
                        ),
                        if (showArrows && current > 0)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: _StoryArrow(
                              icon: Icons.chevron_left_rounded,
                              tooltip: 'Previous',
                              onPressed: () => _step(-1, pageCount),
                            ),
                          ),
                        if (showArrows && current < pageCount - 1)
                          Align(
                            alignment: Alignment.centerRight,
                            child: _StoryArrow(
                              icon: Icons.chevron_right_rounded,
                              tooltip: 'Next',
                              onPressed: () => _step(1, pageCount),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Story progress segments ─────────────────────────────────────────────

class _StoryProgress extends StatelessWidget {
  final int currentPage;
  final int pageCount;

  const _StoryProgress({required this.currentPage, required this.pageCount});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Page ${currentPage + 1} of $pageCount',
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _storyMaxWidth),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(28, 4, 28, 4),
            child: Row(
              children: [
                for (int i = 0; i < pageCount; i++)
                  Expanded(
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 250),
                      margin: const EdgeInsets.symmetric(horizontal: 2),
                      height: 3,
                      decoration: BoxDecoration(
                        color: AppTheme.onBackground.withValues(
                          alpha: i <= currentPage ? 0.95 : 0.2,
                        ),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StoryArrow extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _StoryArrow({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: IconButton(
        icon: Icon(icon, size: 28),
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          foregroundColor: AppTheme.onBackground,
          backgroundColor: AppTheme.onBackground.withValues(alpha: 0.08),
          padding: const EdgeInsets.all(12),
        ),
      ),
    );
  }
}

// ── Story page scaffold ─────────────────────────────────────────────────

/// Exposes a story page's entrance animation to the widgets on it.
class _StoryPageScope extends InheritedWidget {
  final Animation<double> animation;

  const _StoryPageScope({required this.animation, required super.child});

  static Animation<double> of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_StoryPageScope>();
    return scope?.animation ?? kAlwaysCompleteAnimation;
  }

  @override
  bool updateShouldNotify(_StoryPageScope old) => old.animation != animation;
}

/// Lays a story page out as a left-aligned column, centred vertically, and
/// fades its children in one after another the first time it is shown.
class _StoryPage extends StatefulWidget {
  final List<Widget> children;

  /// Painted edge to edge behind the column.
  final Widget? background;

  const _StoryPage({required this.children, this.background});

  @override
  State<_StoryPage> createState() => _StoryPageState();
}

class _StoryPageState extends State<_StoryPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1;
    } else {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Spacers don't take a slot in the stagger.
    var order = 0;
    final children = [
      for (final child in widget.children)
        child is SizedBox ? child : _Reveal(order: order++, child: child),
    ];
    final background = widget.background;

    return _StoryPageScope(
      animation: _controller,
      child: LayoutBuilder(
        builder: (context, constraints) {
          return SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (background != null) Positioned.fill(child: background),
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: _storyMaxWidth,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(28, 24, 28, 40),
                        child: SizedBox(
                          width: double.infinity,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: children,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _Reveal extends StatelessWidget {
  final int order;
  final Widget child;

  const _Reveal({required this.order, required this.child});

  @override
  Widget build(BuildContext context) {
    final animation = _StoryPageScope.of(context);
    final start = (order * 0.08).clamp(0.0, 0.56);
    final curve = Interval(start, start + 0.44, curve: Curves.easeOutCubic);

    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) {
        final t = curve.transform(animation.value);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, (1 - t) * 18),
            child: child,
          ),
        );
      },
    );
  }
}

/// A huge number or word that shrinks rather than wraps.
class _Display extends StatelessWidget {
  final Widget child;

  const _Display({required this.child});

  @override
  Widget build(BuildContext context) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: child,
    );
  }
}

class _CountUp extends StatelessWidget {
  final int value;
  final TextStyle style;

  const _CountUp({required this.value, required this.style});

  @override
  Widget build(BuildContext context) {
    final animation = _StoryPageScope.of(context);
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = Curves.easeOutCubic.transform(animation.value);
        return Text(_fmt((value * t).round()), style: style);
      },
    );
  }
}

// ── Story: Welcome ──────────────────────────────────────────────────────

class _StoryWelcomePage extends StatelessWidget {
  final int year;

  const _StoryWelcomePage({required this.year});

  @override
  Widget build(BuildContext context) {
    return _StoryPage(
      background: const _SparkField(),
      children: [
        Eyebrow('Year in Review', color: AppTheme.primaryLight),
        const SizedBox(height: 8),
        _Display(
          child: _GradientText(
            '$year',
            style: _displayStyle.copyWith(fontSize: 132, letterSpacing: -6),
          ),
        ),
        const SizedBox(height: 16),
        const Text('Your year in music.', style: _headlineStyle),
        const SizedBox(height: 8),
        const Text('A look back at everything you played.', style: _bodyStyle),
        const SizedBox(height: 56),
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Tap to continue',
              style: TextStyle(
                color: AppTheme.onBackgroundMuted,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(width: 6),
            Icon(
              Icons.arrow_forward_rounded,
              color: AppTheme.onBackgroundMuted,
              size: 16,
            ),
          ],
        ),
      ],
    );
  }
}

// ── Story: Total listens ────────────────────────────────────────────────

class _StoryListensPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryListensPage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final perDay = stats.totalListens / _daysCovered(stats.year);

    return _StoryPage(
      children: [
        Eyebrow('Total listens', color: accent),
        const SizedBox(height: 12),
        _Display(
          child: _CountUp(value: stats.totalListens, style: _displayStyle),
        ),
        const SizedBox(height: 12),
        Text(
          stats.totalListens == 1
              ? 'time you pressed play'
              : 'times you pressed play',
          style: _headlineStyle,
        ),
        if (perDay >= 1) ...[
          const SizedBox(height: 20),
          _Pill('About ${_fmt(perDay.round())} a day', color: accent),
        ],
      ],
    );
  }
}

// ── Story: Listening time ───────────────────────────────────────────────

class _StoryTimePage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryTimePage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final hours = stats.totalSeconds ~/ 3600;
    final minutes = (stats.totalSeconds % 3600) ~/ 60;
    final days = hours / 24;

    final String caption;
    if (hours == 0) {
      caption = minutes == 1 ? 'minute of music' : 'minutes of music';
    } else {
      final unit = hours == 1 ? 'hour' : 'hours';
      caption =
          minutes > 0 ? '$unit and $minutes min of music' : '$unit of music';
    }

    return _StoryPage(
      children: [
        Eyebrow('Time listened', color: accent),
        const SizedBox(height: 12),
        _Display(
          child: _CountUp(
            value: hours > 0 ? hours : minutes,
            style: _displayStyle,
          ),
        ),
        const SizedBox(height: 12),
        Text(caption, style: _headlineStyle),
        if (days >= 1) ...[
          const SizedBox(height: 20),
          _Pill(
            "That's ${days.toStringAsFixed(1)} days non-stop",
            color: accent,
          ),
        ],
      ],
    );
  }
}

// ── Story: Variety ──────────────────────────────────────────────────────

class _StoryVarietyPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryVarietyPage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final rows = [
      (stats.uniqueTracks, 'tracks', AppTheme.primary),
      (stats.uniqueArtists, 'artists', AppTheme.secondary),
      (stats.uniqueAlbums, 'albums', AppTheme.favorite),
    ];

    return _StoryPage(
      children: [
        Eyebrow('Variety', color: accent),
        const SizedBox(height: 12),
        const Text('You played', style: _headlineStyle),
        const SizedBox(height: 28),
        for (final (count, label, color) in rows) ...[
          Row(
            children: [
              Container(
                width: 4,
                height: 52,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 18),
              Flexible(
                child: _Display(
                  child: Text(
                    _fmt(count),
                    style: _displayStyle.copyWith(
                      fontSize: 56,
                      letterSpacing: -2,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Text(
                count == 1 ? label.substring(0, label.length - 1) : label,
                style: _bodyStyle.copyWith(fontSize: 20),
              ),
            ],
          ),
          const SizedBox(height: 22),
        ],
      ],
    );
  }
}

// ── Story: Spotlight (#1 track / artist / album) ────────────────────────

class _StorySpotlightPage extends StatelessWidget {
  final TopItem item;
  final String label;
  final IconData icon;
  final Color accent;
  final bool circular;
  final bool isAlbum;

  const _StorySpotlightPage({
    required this.item,
    required this.label,
    required this.icon,
    required this.accent,
    this.circular = false,
    this.isAlbum = false,
  });

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    // Art fills the column on a phone and backs off on short windows.
    final artSize = math
        .min(math.min(screen.width, _storyMaxWidth) - 56, screen.height * 0.4)
        .clamp(140.0, _storyMaxWidth);

    final totalListens = item.totalListens;
    final trackCount = item.albumTrackCount;
    String? playThroughText;
    if (isAlbum &&
        totalListens != null &&
        trackCount != null &&
        trackCount > 0) {
      final playThroughs = totalListens / trackCount;
      playThroughText = 'Played through ${playThroughs.toStringAsFixed(1)}×';
    }
    final subtitle = item.subtitle;

    return _StoryPage(
      children: [
        Eyebrow(label, color: accent),
        const SizedBox(height: 20),
        CoverArtWidget(
          imageUrl: item.coverUrl,
          size: artSize,
          borderRadius: circular ? artSize / 2 : 20,
          placeholderIcon: icon,
          shadow: BoxShadow(
            color: accent.withValues(alpha: 0.45),
            blurRadius: 64,
            spreadRadius: 2,
            offset: const Offset(0, 24),
          ),
        ),
        const SizedBox(height: 32),
        Text(
          item.name,
          style: _headlineStyle.copyWith(
            fontSize: 32,
            fontWeight: FontWeight.w800,
            letterSpacing: -1,
            height: 1.1,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: _bodyStyle.copyWith(fontSize: 18),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _Pill(_plays(item.count), color: accent),
            if (playThroughText != null) _Pill(playThroughText, color: accent),
          ],
        ),
      ],
    );
  }
}

// ── Story: Peak month ───────────────────────────────────────────────────

class _StoryPeakMonthPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryPeakMonthPage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final counts = _monthCounts(stats.monthlyBreakdown);
    final peakIndex = (stats.peakMonth - 1).clamp(0, 11);
    final peakCount = counts[peakIndex];

    // Months with no listens (e.g. the rest of a year still in progress)
    // would drag the "typical month" down to nothing.
    final active = counts.where((c) => c > 0).toList()..sort();
    final median = active.isNotEmpty ? active[active.length ~/ 2] : 0;

    return _StoryPage(
      children: [
        Eyebrow('Peak month', color: accent),
        const SizedBox(height: 12),
        _Display(
          child: Text(
            _fullMonthNames[peakIndex],
            style: _displayStyle.copyWith(fontSize: 76, letterSpacing: -3),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '${_fmt(peakCount)} ${peakCount == 1 ? 'listen' : 'listens'}',
          style: _headlineStyle,
        ),
        const SizedBox(height: 36),
        _PeakBars(counts: counts, peakIndex: peakIndex, accent: accent),
        if (active.length > 1) ...[
          const SizedBox(height: 24),
          Text(
            'A typical month was around ${_fmt(median)}.',
            style: _bodyStyle,
          ),
        ],
      ],
    );
  }
}

class _PeakBars extends StatelessWidget {
  final List<int> counts;
  final int peakIndex;
  final Color accent;

  const _PeakBars({
    required this.counts,
    required this.peakIndex,
    required this.accent,
  });

  static const double _height = 150;

  @override
  Widget build(BuildContext context) {
    final animation = _StoryPageScope.of(context);
    final maxCount = counts.fold<int>(1, math.max);

    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final grow = const Interval(
          0.25,
          1.0,
          curve: Curves.easeOutCubic,
        ).transform(animation.value);

        return Column(
          children: [
            SizedBox(
              height: _height,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (int i = 0; i < 12; i++)
                    Expanded(
                      child: Container(
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        height: math.max(
                          4.0,
                          _height * (counts[i] / maxCount) * grow,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(5),
                          color:
                              i == peakIndex
                                  ? null
                                  : AppTheme.onBackground.withValues(
                                    alpha: 0.18,
                                  ),
                          gradient:
                              i == peakIndex
                                  ? LinearGradient(
                                    begin: Alignment.bottomCenter,
                                    end: Alignment.topCenter,
                                    colors: [accent, lightenForText(accent)],
                                  )
                                  : null,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                for (int i = 0; i < 12; i++)
                  Expanded(
                    child: Center(
                      child: Text(
                        _monthNames[i][0],
                        style: TextStyle(
                          color:
                              i == peakIndex
                                  ? AppTheme.onBackground
                                  : AppTheme.onBackgroundSubtle,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}

// ── Story: Devices ──────────────────────────────────────────────────────

class _StoryDevicesPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryDevicesPage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final total = stats.totalListens;
    final devices = stats.deviceStats;
    final shown = devices.take(5).toList();

    return _StoryPage(
      children: [
        Eyebrow('Your devices', color: accent),
        const SizedBox(height: 12),
        Text(
          'You listened on ${devices.length} devices',
          style: _headlineStyle,
        ),
        const SizedBox(height: 32),
        for (int i = 0; i < shown.length; i++) ...[
          _StoryDeviceRow(
            device: shown[i],
            total: total,
            color:
                i == 0 ? accent : AppTheme.onBackground.withValues(alpha: 0.4),
          ),
          const SizedBox(height: 22),
        ],
      ],
    );
  }
}

class _StoryDeviceRow extends StatelessWidget {
  final DeviceStat device;
  final int total;
  final Color color;

  const _StoryDeviceRow({
    required this.device,
    required this.total,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final animation = _StoryPageScope.of(context);
    final fraction = device.percentageOf(total).clamp(0.0, 1.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Expanded(
              child: Text(
                device.displayName,
                style: const TextStyle(
                  color: AppTheme.onBackground,
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              '${(fraction * 100).toStringAsFixed(0)}%',
              style: const TextStyle(
                color: AppTheme.onBackground,
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              final grow = const Interval(
                0.25,
                1.0,
                curve: Curves.easeOutCubic,
              ).transform(animation.value);
              return LinearProgressIndicator(
                value: fraction * grow,
                minHeight: 8,
                backgroundColor: AppTheme.onBackground.withValues(alpha: 0.1),
                color: color,
              );
            },
          ),
        ),
      ],
    );
  }
}

// ── Story: Listening habits ─────────────────────────────────────────────

class _StoryHabitsPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;

  const _StoryHabitsPage({required this.stats, required this.accent});

  @override
  Widget build(BuildContext context) {
    final s = stats;
    final days = _daysCovered(s.year);
    final listensPerDay = s.totalListens / days;
    final minutesPerDay = s.totalSeconds / 60 / days;

    // The server only sums durations it actually recorded, so average over
    // those listens rather than all of them.
    final timedListens = s.listensWithDuration ?? s.totalListens;
    final avgSeconds =
        timedListens > 0 ? (s.totalSeconds / timedListens).round() : 0;

    final tiles = [
      (
        listensPerDay >= 10
            ? _fmt(listensPerDay.round())
            : listensPerDay.toStringAsFixed(1),
        'listens a day',
      ),
      if (minutesPerDay >= 1) (_fmt(minutesPerDay.round()), 'minutes a day'),
      if (avgSeconds > 0)
        (
          '${avgSeconds ~/ 60}:${(avgSeconds % 60).toString().padLeft(2, '0')}',
          'average listen',
        ),
      if (s.favoritedThisYear.isNotEmpty)
        (
          _fmt(s.favoritedThisYear.length),
          s.favoritedThisYear.length == 1
              ? 'track favorited'
              : 'tracks favorited',
        ),
    ];

    return _StoryPage(
      children: [
        Eyebrow('By the numbers', color: accent),
        const SizedBox(height: 12),
        const Text('Your everyday listening', style: _headlineStyle),
        const SizedBox(height: 28),
        LayoutBuilder(
          builder: (context, constraints) {
            const gap = 12.0;
            final tileWidth = (constraints.maxWidth - gap) / 2;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final (value, label) in tiles)
                  SizedBox(
                    width: tileWidth,
                    child: GlassPanel(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _Display(
                            child: Text(
                              value,
                              style: _displayStyle.copyWith(
                                fontSize: 38,
                                letterSpacing: -1.5,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(label, style: _bodyStyle.copyWith(fontSize: 14)),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

// ── Story: Wrap-up ──────────────────────────────────────────────────────

class _StoryWrapPage extends StatelessWidget {
  final YearReviewStats stats;
  final Color accent;
  final VoidCallback onViewAll;

  const _StoryWrapPage({
    required this.stats,
    required this.accent,
    required this.onViewAll,
  });

  @override
  Widget build(BuildContext context) {
    final s = stats;
    final artists = s.topArtists.take(5).toList();
    final tracks = s.topTracks.take(5).toList();
    final hours = s.totalSeconds ~/ 3600;

    return _StoryPage(
      children: [
        Eyebrow("That's a wrap", color: accent),
        const SizedBox(height: 12),
        Text('Your ${s.year} at a glance', style: _headlineStyle),
        const SizedBox(height: 24),
        GlassPanel(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (artists.isNotEmpty || tracks.isNotEmpty) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (artists.isNotEmpty)
                      Expanded(
                        child: _WrapList(title: 'Top artists', items: artists),
                      ),
                    if (artists.isNotEmpty && tracks.isNotEmpty)
                      const SizedBox(width: 16),
                    if (tracks.isNotEmpty)
                      Expanded(
                        child: _WrapList(title: 'Top tracks', items: tracks),
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                Container(
                  height: 1,
                  color: AppTheme.onBackground.withValues(alpha: 0.1),
                ),
                const SizedBox(height: 16),
              ],
              Row(
                children: [
                  Expanded(
                    child: _WrapStat(
                      value: _fmt(s.totalListens),
                      label: 'Listens',
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: _WrapStat(
                      value:
                          hours > 0 ? _fmt(hours) : _fmt(s.totalSeconds ~/ 60),
                      label: hours > 0 ? 'Hours' : 'Minutes',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: onViewAll,
            icon: const Icon(Icons.list_alt_rounded, size: 20),
            label: const Text(
              'View all stats',
              // Set on the label, not the button style, so the theme's font
              // family is inherited.
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.onBackground,
              foregroundColor: AppTheme.background,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: const StadiumBorder(),
            ),
          ),
        ),
      ],
    );
  }
}

class _WrapList extends StatelessWidget {
  final String title;
  final List<TopItem> items;

  const _WrapList({required this.title, required this.items});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Eyebrow(title),
        const SizedBox(height: 12),
        for (int i = 0; i < items.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  child: Text(
                    '${i + 1}',
                    style: const TextStyle(
                      color: AppTheme.onBackgroundSubtle,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    items[i].name,
                    style: const TextStyle(
                      color: AppTheme.onBackground,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _WrapStat extends StatelessWidget {
  final String value;
  final String label;

  const _WrapStat({required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Eyebrow(label),
        const SizedBox(height: 4),
        _Display(
          child: Text(
            value,
            style: _displayStyle.copyWith(fontSize: 30, letterSpacing: -1),
          ),
        ),
      ],
    );
  }
}

// ── Details view (scrollable list) ──────────────────────────────────────

class _DetailsView extends StatelessWidget {
  final YearReviewStats stats;

  const _DetailsView({required this.stats});

  @override
  Widget build(BuildContext context) {
    const gap = SizedBox(height: 28);

    final sections = <Widget>[
      const SizedBox(height: 8),
      _HeroCard(stats: stats),
      const SizedBox(height: 12),
      _Podium(stats: stats),
      gap,

      const _SectionTitle(title: 'Month by Month'),
      _MonthlyChart(monthly: stats.monthlyBreakdown),
      gap,

      if (stats.deviceStats.length > 1) ...[
        const _SectionTitle(title: 'Your Devices'),
        _DeviceStatsCard(stats: stats),
        gap,
      ],

      if (stats.favoritedThisYear.isNotEmpty &&
          stats.lovedTopTracks.isNotEmpty &&
          stats.unlovedTopTracks.isNotEmpty) ...[
        _LovedVsListenedSection(stats: stats),
        gap,
      ],

      if (stats.topTracks.length > 1) ...[
        _SectionTitle(
          title: 'Top Tracks',
          trailing: _CreatePlaylistButton(stats: stats),
        ),
        _RankedList(items: stats.topTracks, type: 'track'),
        gap,
      ],

      if (stats.topArtists.length > 1) ...[
        const _SectionTitle(title: 'Top Artists'),
        _RankedList(items: stats.topArtists, type: 'artist'),
        gap,
      ],

      if (stats.topAlbums.length > 1) ...[
        const _SectionTitle(title: 'Top Albums'),
        _RankedList(items: stats.topAlbums, type: 'album'),
        gap,
      ],

      const SizedBox(height: 24),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        // Inset the content rather than the scroll view so the whole window
        // still scrolls on desktop.
        final inset = math.max(
          0.0,
          (constraints.maxWidth - _detailsMaxWidth) / 2,
        );
        return CustomScrollView(
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          slivers: [
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: inset),
              sliver: SliverList.list(children: sections),
            ),
          ],
        );
      },
    );
  }
}

// ── Hero card ───────────────────────────────────────────────────────────

class _HeroCard extends StatelessWidget {
  final YearReviewStats stats;

  const _HeroCard({required this.stats});

  @override
  Widget build(BuildContext context) {
    final totals = [
      (stats.totalListens, 'Listens'),
      (stats.uniqueTracks, 'Tracks'),
      (stats.uniqueArtists, 'Artists'),
      (stats.uniqueAlbums, 'Albums'),
    ];

    final card = Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: AppTheme.onBackground.withValues(alpha: 0.08),
        ),
      ),
      child: Stack(
        children: [
          const Positioned.fill(
            child: CustomPaint(
              painter: AuroraPainter(color: AppTheme.violet, intensity: 1.15),
            ),
          ),
          const Positioned.fill(child: _SparkField()),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Eyebrow('Year in Review', color: AppTheme.primaryLight),
                const SizedBox(height: 4),
                _GradientText(
                  '${stats.year}',
                  style: _displayStyle.copyWith(
                    fontSize: 72,
                    letterSpacing: -3,
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Icon(
                      Icons.headphones_rounded,
                      color: AppTheme.onBackground,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        '${stats.formattedTotalTime} of listening',
                        style: const TextStyle(
                          color: AppTheme.onBackground,
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Container(
                  height: 1,
                  color: AppTheme.onBackground.withValues(alpha: 0.1),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    for (final (value, label) in totals)
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _Display(
                              child: Text(
                                _fmt(value),
                                style: const TextStyle(
                                  color: AppTheme.onBackground,
                                  fontSize: 22,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.5,
                                ),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              label,
                              style: const TextStyle(
                                color: AppTheme.onBackgroundMuted,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );

    if (MediaQuery.disableAnimationsOf(context)) return card;

    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 600),
      curve: Curves.easeOutCubic,
      child: card,
      builder:
          (context, t, child) => Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, (1 - t) * 20),
              child: child,
            ),
          ),
    );
  }
}

// ── Section title ───────────────────────────────────────────────────────

class _SectionTitle extends StatelessWidget {
  final String title;
  final Widget? trailing;

  const _SectionTitle({required this.title, this.trailing});

  @override
  Widget build(BuildContext context) {
    final trailing = this.trailing;

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 16, 12),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                color: AppTheme.onBackground,
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    );
  }
}

// ── Podium (#1 track / artist / album) ──────────────────────────────────

class _Podium extends StatelessWidget {
  final YearReviewStats stats;

  const _Podium({required this.stats});

  @override
  Widget build(BuildContext context) {
    final topTrack = stats.topTrack;
    final topArtist = stats.topArtist;
    final topAlbum = stats.topAlbum;

    final entries = [
      if (topTrack != null)
        (topTrack, '#1 track', Icons.music_note_rounded, AppTheme.primary),
      if (topArtist != null)
        (topArtist, '#1 artist', Icons.person_rounded, AppTheme.secondary),
      if (topAlbum != null)
        (topAlbum, '#1 album', Icons.album_rounded, AppTheme.favorite),
    ];
    if (entries.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final sideBySide = constraints.maxWidth >= 600;

          final cards = [
            for (final (item, label, icon, fallback) in entries)
              _SpotlightCard(
                item: item,
                label: label,
                icon: icon,
                fallbackAccent: fallback,
                circular: icon == Icons.person_rounded,
                vertical: sideBySide,
              ),
          ];

          if (sideBySide) {
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int i = 0; i < cards.length; i++) ...[
                    if (i > 0) const SizedBox(width: 12),
                    Expanded(child: cards[i]),
                  ],
                ],
              ),
            );
          }

          return Column(
            children: [
              for (int i = 0; i < cards.length; i++) ...[
                if (i > 0) const SizedBox(height: 12),
                cards[i],
              ],
            ],
          );
        },
      ),
    );
  }
}

class _SpotlightCard extends ConsumerWidget {
  final TopItem item;
  final String label;
  final IconData icon;
  final Color fallbackAccent;
  final bool circular;

  /// Art above the text (side-by-side podium) instead of beside it.
  final bool vertical;

  const _SpotlightCard({
    required this.item,
    required this.label,
    required this.icon,
    required this.fallbackAccent,
    this.circular = false,
    this.vertical = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final paletteAsync = ref.watch(
      paletteColorsProvider(encodePaletteKey(item.coverUrl, null)),
    );
    final palette = paletteAsync.maybeWhen(
      data: (color) => color,
      orElse: () => AppTheme.primary,
    );
    // AppTheme.primary means "no art accent" (missing art or the setting is
    // off), so give each card its own theme colour instead of three blues.
    final accent = palette == AppTheme.primary ? fallbackAccent : palette;

    final artSize = vertical ? 96.0 : 76.0;
    final subtitle = item.subtitle;

    final art = CoverArtWidget(
      imageUrl: item.coverUrl,
      size: artSize,
      borderRadius: circular ? artSize / 2 : 12,
      placeholderIcon: icon,
    );

    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Eyebrow(label, color: accent),
        const SizedBox(height: 6),
        Text(
          item.name,
          style: const TextStyle(
            color: AppTheme.onBackground,
            fontSize: 17,
            fontWeight: FontWeight.w700,
            height: 1.2,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: const TextStyle(
              color: AppTheme.onBackgroundMuted,
              fontSize: 13,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        const SizedBox(height: 6),
        Text(
          _plays(item.count),
          style: TextStyle(
            color: lightenForText(accent),
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.28),
            accent.withValues(alpha: 0.08),
          ],
        ),
        border: Border.all(color: accent.withValues(alpha: 0.28)),
      ),
      child:
          vertical
              ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [art, const SizedBox(height: 14), text],
              )
              : Row(
                children: [
                  art,
                  const SizedBox(width: 16),
                  Expanded(child: text),
                ],
              ),
    );
  }
}

// ── Create playlist from top tracks ─────────────────────────────────────

class _CreatePlaylistButton extends ConsumerWidget {
  final YearReviewStats stats;

  const _CreatePlaylistButton({required this.stats});

  Future<void> _createPlaylist(BuildContext context, WidgetRef ref) async {
    final api = ref.read(cachedFunkwhaleApiProvider);
    try {
      final topIds = await ListenHistoryService.getTopTrackIdsForYear(
        stats.year,
        limit: stats.topTracks.length,
      );
      Analytics.track('year_review_create_playlist_initiated', {
        'year': stats.year,
        'top_tracks_count': topIds.length,
      });

      if (!context.mounted) return;
      if (topIds.isEmpty) {
        Analytics.track('year_review_create_playlist_no_tracks', {
          'year': stats.year,
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('No tracks to add')));
        return;
      }

      final nameController = TextEditingController(
        text: 'Top tracks ${stats.year}',
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          nameController.selection = TextSelection(
            baseOffset: 0,
            extentOffset: nameController.text.length,
          );
        } catch (_) {}
      });
      final name = await showDialog<String?>(
        context: context,
        builder:
            (ctx) => AlertDialog(
              title: const Text('Create playlist'),
              content: TextField(
                controller: nameController,
                decoration: const InputDecoration(labelText: 'Playlist name'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(null),
                  child: const Text('Cancel'),
                ),
                TextButton(
                  onPressed:
                      () => Navigator.of(ctx).pop(nameController.text.trim()),
                  child: const Text('Create'),
                ),
              ],
            ),
      );

      if (name == null || name.isEmpty) {
        Analytics.track('year_review_create_playlist_cancelled', {
          'year': stats.year,
        });
        return;
      }

      final playlist = await api.createPlaylist(name: name);
      await api.addTracksToPlaylist(playlist.id, topIds);

      Analytics.track('year_review_create_playlist_created', {
        'year': stats.year,
        'track_count': topIds.length,
      });

      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Playlist created')));
    } catch (e) {
      Analytics.track('year_review_create_playlist_failed', {
        'year': stats.year,
        'had_error': true,
        'error_type': e.runtimeType.toString(),
      });
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Failed to create playlist')),
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: AppTheme.onBackground,
        backgroundColor: AppTheme.surfaceContainer,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        shape: const StadiumBorder(),
      ),
      icon: const Icon(Icons.playlist_add_rounded, size: 18),
      label: const Text('Create Playlist'),
      onPressed: () => _createPlaylist(context, ref),
    );
  }
}

// ── Device stats card (details view) ────────────────────────────────────

class _DeviceStatsCard extends StatelessWidget {
  final YearReviewStats stats;

  const _DeviceStatsCard({required this.stats});

  @override
  Widget build(BuildContext context) {
    final total = stats.totalListens;
    if (total == 0) return const SizedBox.shrink();

    final devices = stats.deviceStats;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (int i = 0; i < devices.length; i++)
            Padding(
              padding: EdgeInsets.only(bottom: i < devices.length - 1 ? 16 : 0),
              child: _DeviceRow(
                device: devices[i],
                total: total,
                rank: i + 1,
                showSeconds: devices.every((d) => d.totalSeconds > 0),
              ),
            ),
        ],
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  final DeviceStat device;
  final int total;
  final int rank;
  final bool showSeconds;

  const _DeviceRow({
    required this.device,
    required this.total,
    required this.rank,
    required this.showSeconds,
  });

  @override
  Widget build(BuildContext context) {
    final pct = device.percentageOf(total);
    final pctStr = '${(pct * 100).toStringAsFixed(0)}%';
    final detail = [
      _plays(device.listenCount),
      if (showSeconds && device.totalSeconds > 0)
        _formatSeconds(device.totalSeconds),
    ].join(' · ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                device.displayName,
                style: const TextStyle(
                  color: AppTheme.onBackground,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              pctStr,
              style: const TextStyle(
                color: AppTheme.onBackground,
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: pct,
            minHeight: 6,
            backgroundColor: AppTheme.onBackground.withValues(alpha: 0.08),
            color: rank == 1 ? AppTheme.primary : AppTheme.onBackgroundMuted,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          detail,
          style: const TextStyle(
            color: AppTheme.onBackgroundMuted,
            fontSize: 12,
          ),
        ),
      ],
    );
  }

  static String _formatSeconds(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    if (h > 0) return '${_fmt(h)}h ${m}m';
    return '${m}m';
  }
}

// ── Loved vs. Listened section ──────────────────────────────────────────

/// Contrasts which tracks the user explicitly favorited this year with the
/// tracks they actually played the most (but perhaps never favorited).
class _LovedVsListenedSection extends StatelessWidget {
  final YearReviewStats stats;

  const _LovedVsListenedSection({required this.stats});

  @override
  Widget build(BuildContext context) {
    // Decide which "loved" list to surface:
    //   • Prefer tracks favourited *this specific year* — most relevant.
    //   • Fall back to currently-favourited tracks from the top-listened list.
    final lovedItems =
        stats.favoritedThisYear.isNotEmpty
            ? stats.favoritedThisYear
                .take(5)
                .map(
                  (f) => _LoveTile(
                    trackTitle: f.trackTitle,
                    artistName: f.artistName,
                    coverUrl: f.coverUrl,
                    listenCount: f.listenCount,
                    isFavorited: true,
                  ),
                )
                .toList()
            : stats.lovedTopTracks
                .take(5)
                .map(
                  (t) => _LoveTile(
                    trackTitle: t.name,
                    artistName: t.subtitle ?? '',
                    coverUrl: t.coverUrl,
                    listenCount: t.count,
                    isFavorited: true,
                  ),
                )
                .toList();

    final unlovedItems =
        stats.unlovedTopTracks
            .take(5)
            .map(
              (t) => _LoveTile(
                trackTitle: t.name,
                artistName: t.subtitle ?? '',
                coverUrl: t.coverUrl,
                listenCount: t.count,
                isFavorited: false,
              ),
            )
            .toList();

    // Don't render the section at all if both halves are empty.
    if (lovedItems.isEmpty && unlovedItems.isEmpty) return const SizedBox();

    // When the user did not favorite any tracks during the requested year
    // we show alternate wording so the UI doesn't read like a contrast ("vs")
    // when only a single column is rendered.
    final noFavoritedThisYear = stats.favoritedThisYear.isEmpty;
    final sectionTitle =
        noFavoritedThisYear ? 'Most Played' : 'Loved vs. Listened';
    final sectionSubtitle =
        noFavoritedThisYear
            ? 'Your most-played tracks'
            : 'What you favorited vs. what you played most';

    final hasLovedLabel =
        stats.favoritedThisYear.isNotEmpty
            ? 'Favorited This Year'
            : 'Most Played';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Section header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  sectionTitle,
                  style: const TextStyle(
                    color: AppTheme.onBackground,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  sectionSubtitle,
                  style: const TextStyle(
                    color: AppTheme.onBackgroundMuted,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Two-column layout on wide screens; stacked on narrow.
          LayoutBuilder(
            builder: (context, constraints) {
              final isWide = constraints.maxWidth >= 600;

              if (isWide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (lovedItems.isNotEmpty)
                      Expanded(
                        child: _LoveColumn(
                          label: hasLovedLabel,
                          icon: Icons.favorite_rounded,
                          accentColor: AppTheme.favorite,
                          items: lovedItems,
                        ),
                      ),
                    if (lovedItems.isNotEmpty && unlovedItems.isNotEmpty)
                      const SizedBox(width: 12),
                    if (unlovedItems.isNotEmpty)
                      Expanded(
                        child: _LoveColumn(
                          label: 'Hidden Gems',
                          icon: Icons.auto_awesome_rounded,
                          accentColor: AppTheme.secondary,
                          items: unlovedItems,
                        ),
                      ),
                  ],
                );
              }

              return Column(
                children: [
                  if (lovedItems.isNotEmpty)
                    _LoveColumn(
                      label: hasLovedLabel,
                      icon: Icons.favorite_rounded,
                      accentColor: AppTheme.favorite,
                      items: lovedItems,
                    ),
                  if (lovedItems.isNotEmpty && unlovedItems.isNotEmpty)
                    const SizedBox(height: 12),
                  if (unlovedItems.isNotEmpty)
                    _LoveColumn(
                      label: 'Hidden Gems',
                      icon: Icons.auto_awesome_rounded,
                      accentColor: AppTheme.secondary,
                      items: unlovedItems,
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _LoveColumn extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color accentColor;
  final List<_LoveTile> items;

  const _LoveColumn({
    required this.label,
    required this.icon,
    required this.accentColor,
    required this.items,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(18),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Column header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
            child: Row(
              children: [
                Icon(icon, color: accentColor, size: 16),
                const SizedBox(width: 8),
                Eyebrow(label, color: accentColor),
              ],
            ),
          ),
          const Divider(height: 1, thickness: 0.5, color: AppTheme.divider),
          // Track rows
          for (int i = 0; i < items.length; i++)
            _buildRow(items[i], isLast: i == items.length - 1),
        ],
      ),
    );
  }

  Widget _buildRow(_LoveTile tile, {required bool isLast}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        border:
            isLast
                ? null
                : const Border(
                  bottom: BorderSide(color: AppTheme.divider, width: 0.5),
                ),
      ),
      child: Row(
        children: [
          // Cover art
          CoverArtWidget(
            imageUrl: tile.coverUrl,
            size: 40,
            borderRadius: 8,
            placeholderIcon: Icons.music_note_rounded,
          ),
          const SizedBox(width: 12),
          // Title + artist
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tile.trackTitle,
                  style: const TextStyle(
                    color: AppTheme.onBackground,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (tile.artistName.isNotEmpty) ...[
                  const SizedBox(height: 1),
                  Text(
                    tile.artistName,
                    style: const TextStyle(
                      color: AppTheme.onBackgroundMuted,
                      fontSize: 12,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          // Play count
          if (tile.listenCount > 0)
            Text(
              '${_fmt(tile.listenCount)}×',
              style: TextStyle(
                color: accentColor,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      ),
    );
  }
}

/// Simple data holder for a single row in [_LoveColumn].
class _LoveTile {
  final String trackTitle;
  final String artistName;
  final String? coverUrl;
  final int listenCount;
  final bool isFavorited;

  const _LoveTile({
    required this.trackTitle,
    required this.artistName,
    this.coverUrl,
    required this.listenCount,
    required this.isFavorited,
  });
}

// ── Monthly chart ───────────────────────────────────────────────────────

class _MonthlyChart extends StatefulWidget {
  final List<MonthlyListens> monthly;

  const _MonthlyChart({required this.monthly});

  @override
  State<_MonthlyChart> createState() => _MonthlyChartState();
}

class _MonthlyChartState extends State<_MonthlyChart> {
  int? _highlightedIndex;

  static const double _barArea = 132;

  @override
  Widget build(BuildContext context) {
    final counts = _monthCounts(widget.monthly);
    // Find max for scaling
    final maxCount = counts.fold<int>(1, math.max);

    return TapRegion(
      onTapOutside: (_) => setState(() => _highlightedIndex = null),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 16),
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
        decoration: BoxDecoration(
          color: AppTheme.surfaceContainer,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: _barArea + 20,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: List.generate(12, (i) {
                  final count = counts[i];
                  final fraction = count / maxCount;
                  final isTop = count == maxCount && count > 0;
                  final isHighlighted = _highlightedIndex == i || isTop;
                  return Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        setState(() {
                          _highlightedIndex = _highlightedIndex == i ? null : i;
                        });
                      },
                      child: MouseRegion(
                        onEnter: (_) => setState(() => _highlightedIndex = i),
                        onExit: (_) => setState(() => _highlightedIndex = null),
                        cursor: SystemMouseCursors.click,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              if (isHighlighted)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      _fmt(count),
                                      style: TextStyle(
                                        color:
                                            isTop
                                                ? AppTheme.secondary
                                                : AppTheme.onBackground,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                              AnimatedContainer(
                                duration: const Duration(milliseconds: 600),
                                curve: Curves.easeOutCubic,
                                width: double.infinity,
                                height:
                                    count > 0
                                        ? (fraction * _barArea).clamp(
                                          4.0,
                                          _barArea,
                                        )
                                        : 4.0,
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(5),
                                  gradient:
                                      count > 0
                                          ? LinearGradient(
                                            begin: Alignment.bottomCenter,
                                            end: Alignment.topCenter,
                                            colors:
                                                isHighlighted
                                                    ? const [
                                                      AppTheme.primary,
                                                      AppTheme.secondary,
                                                    ]
                                                    : [
                                                      AppTheme.primary
                                                          .withValues(
                                                            alpha: 0.3,
                                                          ),
                                                      AppTheme.primary
                                                          .withValues(
                                                            alpha: 0.75,
                                                          ),
                                                    ],
                                          )
                                          : null,
                                  color:
                                      count == 0
                                          ? AppTheme.surfaceContainerHigh
                                          : null,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                }),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: List.generate(12, (i) {
                final isTop = counts[i] == maxCount && counts[i] > 0;
                return Expanded(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        _monthNames[i],
                        style: TextStyle(
                          color:
                              isTop
                                  ? AppTheme.onBackground
                                  : AppTheme.onBackgroundSubtle,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Ranked list (top tracks/artists/albums) ─────────────────────────────

class _RankedList extends StatelessWidget {
  final List<TopItem> items;
  final String type;

  const _RankedList({required this.items, required this.type});

  IconData get _placeholderIcon {
    switch (type) {
      case 'artist':
        return Icons.person_rounded;
      case 'album':
        return Icons.album_rounded;
      default:
        return Icons.music_note_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final maxCount = items.fold<int>(1, (m, t) => t.count > m ? t.count : m);

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: AppTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(18),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (int i = 0; i < items.length; i++)
            _RankedItem(
              rank: i + 1,
              item: items[i],
              placeholderIcon: _placeholderIcon,
              circularArt: type == 'artist',
              isLast: i == items.length - 1,
              maxCount: maxCount,
            ),
        ],
      ),
    );
  }
}

class _RankedItem extends ConsumerWidget {
  final int rank;
  final TopItem item;
  final IconData placeholderIcon;
  final bool circularArt;
  final bool isLast;
  final int maxCount;

  const _RankedItem({
    required this.rank,
    required this.item,
    required this.placeholderIcon,
    required this.circularArt,
    required this.isLast,
    required this.maxCount,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fillFraction =
        maxCount > 0 ? (item.count / maxCount).clamp(0.0, 1.0) : 0.0;

    final paletteAsync = ref.watch(
      paletteColorsProvider(encodePaletteKey(item.coverUrl, null)),
    );
    final accentColor = paletteAsync.maybeWhen(
      data: (color) => color,
      orElse: () => AppTheme.primary,
    );
    final subtitle = item.subtitle;

    return Stack(
      children: [
        // Subtle background fill bar showing relative play count
        Positioned.fill(
          child: Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(
              widthFactor: fillFraction,
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: [
                      accentColor.withValues(alpha: 0.16),
                      accentColor.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            border:
                isLast
                    ? null
                    : const Border(
                      bottom: BorderSide(color: AppTheme.divider, width: 0.5),
                    ),
          ),
          child: Row(
            children: [
              // Rank number
              SizedBox(
                width: 26,
                child: Text(
                  '$rank',
                  style: TextStyle(
                    color:
                        rank <= 3
                            ? AppTheme.onBackground
                            : AppTheme.onBackgroundSubtle,
                    fontSize: rank <= 3 ? 18 : 15,
                    fontWeight: rank <= 3 ? FontWeight.w800 : FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // Cover art
              CoverArtWidget(
                imageUrl: item.coverUrl,
                size: 44,
                borderRadius: circularArt ? 22 : 8,
                placeholderIcon: placeholderIcon,
              ),
              const SizedBox(width: 12),
              // Info
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      style: const TextStyle(
                        color: AppTheme.onBackground,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 1),
                      Text(
                        subtitle,
                        style: const TextStyle(
                          color: AppTheme.onBackgroundMuted,
                          fontSize: 12,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              // Play count
              Text(
                _fmt(item.count),
                style: const TextStyle(
                  color: AppTheme.onBackgroundMuted,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ── Year selector screen (entry point) ──────────────────────────────────

class YearReviewSelectorScreen extends ConsumerWidget {
  const YearReviewSelectorScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final yearsAsync = ref.watch(availableYearsProvider);
    final currentYear = DateTime.now().year;

    /// Keeps a centred message pull-to-refreshable.
    Widget centered(Widget child) {
      return LayoutBuilder(
        builder:
            (context, constraints) => SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: SizedBox(
                height: constraints.maxHeight,
                child: Center(child: child),
              ),
            ),
      );
    }

    return Scaffold(
      backgroundColor: AppTheme.background,
      body: SafeArea(
        child: Column(
          children: [
            const _AppBarRow(title: 'Year in Review'),
            Expanded(
              child: AppRefreshIndicator(
                onRefresh: () async {
                  ref.invalidate(availableYearsProvider);
                  await ref.read(availableYearsProvider.future);
                },
                child: yearsAsync.when(
                  loading:
                      () => centered(
                        const CircularProgressIndicator(
                          color: AppTheme.primary,
                        ),
                      ),
                  error:
                      (error, stack) => centered(
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.error_outline,
                              color: AppTheme.error,
                              size: 48,
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              'Could not load data',
                              style: TextStyle(
                                color: AppTheme.onBackgroundMuted,
                                fontSize: 16,
                              ),
                            ),
                            TextButton(
                              onPressed:
                                  () => ref.invalidate(availableYearsProvider),
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      ),
                  data: (years) {
                    // Always show current year, even if no data yet
                    final allYears =
                        {currentYear, ...years}.toList()
                          ..sort((a, b) => b.compareTo(a));

                    return LayoutBuilder(
                      builder: (context, constraints) {
                        final inset = math.max(
                          0.0,
                          (constraints.maxWidth - _detailsMaxWidth) / 2,
                        );
                        return ListView.builder(
                          padding: EdgeInsets.fromLTRB(
                            16 + inset,
                            12,
                            16 + inset,
                            24,
                          ),
                          itemCount: allYears.length,
                          itemBuilder: (context, index) {
                            final year = allYears[index];
                            return _YearCard(
                              year: year,
                              isCurrent: year == currentYear,
                              hasData: years.contains(year),
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _YearCard extends StatelessWidget {
  final int year;
  final bool isCurrent;
  final bool hasData;

  const _YearCard({
    required this.year,
    required this.isCurrent,
    required this.hasData,
  });

  void _open(BuildContext context) {
    Analytics.track('year_review_opened', {
      'year': year,
      'is_current_year': isCurrent,
      'has_data': hasData,
    });
    context.push('/year-review/$year');
  }

  @override
  Widget build(BuildContext context) {
    final subtitle =
        hasData
            ? isCurrent
                ? 'In progress — see your stats so far'
                : 'View your listening recap'
            : 'No data yet';

    final yearStyle = _displayStyle.copyWith(
      fontSize: isCurrent ? 64 : 32,
      letterSpacing: isCurrent ? -3 : -1,
    );

    final chevron = Icon(
      Icons.chevron_right_rounded,
      color: isCurrent ? AppTheme.onBackground : AppTheme.onBackgroundSubtle,
      size: 24,
    );

    final Widget content;
    if (isCurrent) {
      content = Padding(
        padding: const EdgeInsets.fromLTRB(24, 22, 16, 22),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Eyebrow('This year', color: AppTheme.primaryLight),
                  const SizedBox(height: 4),
                  _GradientText('$year', style: yearStyle),
                  const SizedBox(height: 10),
                  Text(subtitle, style: _bodyStyle.copyWith(fontSize: 14)),
                ],
              ),
            ),
            chevron,
          ],
        ),
      );
    } else {
      content = Padding(
        padding: const EdgeInsets.fromLTRB(24, 18, 16, 18),
        child: Row(
          children: [
            Text('$year', style: yearStyle),
            const SizedBox(width: 18),
            Expanded(
              child: Text(subtitle, style: _bodyStyle.copyWith(fontSize: 14)),
            ),
            chevron,
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: isCurrent ? AppTheme.surface : AppTheme.surfaceContainer,
          borderRadius: BorderRadius.circular(isCurrent ? 24 : 18),
          border:
              isCurrent
                  ? Border.all(
                    color: AppTheme.onBackground.withValues(alpha: 0.08),
                  )
                  : null,
        ),
        child: Stack(
          children: [
            if (isCurrent)
              const Positioned.fill(
                child: CustomPaint(
                  painter: AuroraPainter(
                    color: AppTheme.violet,
                    intensity: 1.15,
                  ),
                ),
              ),
            Material(
              color: AppTheme.onBackground.withValues(alpha: 0),
              child: InkWell(onTap: () => _open(context), child: content),
            ),
          ],
        ),
      ),
    );
  }
}
