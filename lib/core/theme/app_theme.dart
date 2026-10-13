import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';

class AppTheme {
  AppTheme._();

  // ── Core palette ──────────────────────────────────────────────────────
  static const Color background = Color(0xFF000000); // AMOLED black
  static const Color surface = Color(0xFF0A0A0A);
  static const Color surfaceContainer = Color(0xFF121212);
  static const Color surfaceContainerHigh = Color(0xFF1A1A1A);
  static const Color surfaceContainerHighest = Color(0xFF222222);
  static const Color primary = Color(0xFF0992F2); // Funkwhale purple-ish
  static const Color primaryLight = Color.fromARGB(255, 108, 213, 255);
  static const Color secondary = Color(0xFF00D4AA); // Teal accent
  static const Color violet = Color(0xFF6C63FF); // Gradient / recap accent
  static const Color error = Color(0xFFFF6B6B);
  static const Color favorite = Color(0xFFFF6B9D); // Heart / favorites accent
  static const Color onBackground = Color(0xFFFFFFFF);
  static const Color onBackgroundMuted = Color(0xFFB3B3B3);
  static const Color onBackgroundSubtle = Color(0xFF666666);
  static const Color divider = Color(0xFF1E1E1E);

  // ── Translucent surfaces ──────────────────────────────────────────────
  // For panels that sit on a glow or artwork tint, where an opaque grey
  // would punch a hole in the colour behind it.
  static final Color glassFill = onBackground.withValues(alpha: 0.06);
  static final Color glassFillStrong = onBackground.withValues(alpha: 0.1);
  static final Color glassBorder = onBackground.withValues(alpha: 0.1);

  /// Opaque primary tint behind a selected item (nav destination, segment).
  static final Color selectionFill = Color.alphaBlend(
    primary.withValues(alpha: 0.22),
    surfaceContainer,
  );

  // ── Corner radii ──────────────────────────────────────────────────────
  static const double radiusSmall = 10;
  static const double radiusMedium = 14;
  static const double radiusLarge = 20;
  static const double radiusXLarge = 24;

  // ── Gradients ─────────────────────────────────────────────────────────
  static const LinearGradient primaryGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [violet, secondary],
  );

  /// Ambient page tint for now-playing (full-screen + side panel).
  ///
  /// Fades the accent to fully transparent by the ~2/3 mark so the lower third
  /// stays pure background. Uses alpha-only stops of the same hue (never an
  /// opaque black stop) so the mid-page doesn't re-strengthen from alpha
  /// ramping up while RGB collapses to black.
  static LinearGradient nowPlayingTint(Color accentColor) => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      accentColor.withValues(alpha: 0.35),
      accentColor.withValues(alpha: 0.12),
      accentColor.withValues(alpha: 0.0),
    ],
    stops: const [0.0, 0.35, 0.75],
  );

  static LinearGradient get subtleFade => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [primary.withValues(alpha: 0.06), Colors.transparent],
  );

  /// Returns a lighter variant of [baseColor] to use as the second stop in a
  /// two-colour gradient progress bar / seek bar.
  ///
  /// When album art yields a custom dominant colour, lightness is bumped by
  /// +0.18. When the player falls back to the default primary, [primaryLight]
  /// is returned so the gradient always looks intentional.
  static Color gradientSecondColor(
    Color baseColor,
    AsyncValue<Color> dominantColorAsync,
  ) {
    final hasCustomColor =
        dominantColorAsync.hasValue &&
        dominantColorAsync.value != AppTheme.primary;

    if (hasCustomColor) {
      final hsl = HSLColor.fromColor(baseColor);
      return hsl
          .withLightness((hsl.lightness + 0.18).clamp(0.0, 1.0))
          .toColor();
    } else {
      return AppTheme.primaryLight;
    }
  }

  // ── Shared text styles ────────────────────────────────────────────────

  /// Label style for every themed button. Pass this (or a `copyWith` of it)
  /// rather than a bare [TextStyle] when overriding a button's `textStyle`.
  static TextStyle get buttonTextStyle =>
      GoogleFonts.inter(fontSize: 15, fontWeight: FontWeight.w600);

  /// Large page heading (home greeting, tab titles).
  static const TextStyle pageTitle = TextStyle(
    color: onBackground,
    fontSize: 30,
    fontWeight: FontWeight.w800,
    letterSpacing: -1,
    height: 1.1,
  );

  /// Heading above a content section (carousel, list group).
  static const TextStyle sectionTitle = TextStyle(
    color: onBackground,
    fontSize: 22,
    fontWeight: FontWeight.w800,
    letterSpacing: -0.5,
  );

  // ── Theme data ────────────────────────────────────────────────────────
  static ThemeData get darkTheme {
    final base = ThemeData.dark();
    final textTheme = GoogleFonts.interTextTheme(base.textTheme).copyWith(
      headlineLarge: GoogleFonts.inter(
        fontSize: 28,
        fontWeight: FontWeight.w700,
        color: onBackground,
        letterSpacing: -0.5,
      ),
      headlineMedium: GoogleFonts.inter(
        fontSize: 22,
        fontWeight: FontWeight.w700,
        color: onBackground,
        letterSpacing: -0.3,
      ),
      headlineSmall: GoogleFonts.inter(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: onBackground,
      ),
      titleLarge: GoogleFonts.inter(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: onBackground,
      ),
      titleMedium: GoogleFonts.inter(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: onBackground,
      ),
      titleSmall: GoogleFonts.inter(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: onBackgroundMuted,
      ),
      bodyLarge: GoogleFonts.inter(
        fontSize: 16,
        fontWeight: FontWeight.w400,
        color: onBackground,
      ),
      bodyMedium: GoogleFonts.inter(
        fontSize: 14,
        fontWeight: FontWeight.w400,
        color: onBackgroundMuted,
      ),
      bodySmall: GoogleFonts.inter(
        fontSize: 12,
        fontWeight: FontWeight.w400,
        color: onBackgroundSubtle,
      ),
      labelLarge: GoogleFonts.inter(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: onBackground,
      ),
      labelMedium: GoogleFonts.inter(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        color: onBackgroundMuted,
      ),
      labelSmall: GoogleFonts.inter(
        fontSize: 10,
        fontWeight: FontWeight.w500,
        color: onBackgroundSubtle,
        letterSpacing: 0.5,
      ),
    );

    return base.copyWith(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: background,
      // Spell out the Material 3 surface roles: the defaults are a
      // purple-tinted grey that reads as a different app on AMOLED black.
      colorScheme: ColorScheme.dark(
        surface: surface,
        surfaceContainerLowest: background,
        surfaceContainerLow: surface,
        surfaceContainer: surfaceContainer,
        surfaceContainerHigh: surfaceContainerHigh,
        surfaceContainerHighest: surfaceContainerHighest,
        surfaceTint: Colors.transparent,
        primary: primary,
        onPrimary: Colors.white,
        primaryContainer: selectionFill,
        onPrimaryContainer: onBackground,
        secondary: secondary,
        onSecondary: Colors.black,
        secondaryContainer: selectionFill,
        onSecondaryContainer: onBackground,
        tertiary: violet,
        error: error,
        onSurface: onBackground,
        onSurfaceVariant: onBackgroundMuted,
        outline: onBackgroundSubtle,
        outlineVariant: divider,
      ),
      canvasColor: surfaceContainerHigh,
      textTheme: textTheme,
      appBarTheme: AppBarTheme(
        backgroundColor: background,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.headlineMedium,
        iconTheme: const IconThemeData(color: onBackground),
        // Android edge-to-edge: keep the system bar zones transparent so the
        // underlying screen (including top gradients) shows through them.
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
        ),
      ),
      bottomNavigationBarTheme: const BottomNavigationBarThemeData(
        backgroundColor: surfaceContainer,
        selectedItemColor: primary,
        unselectedItemColor: onBackgroundSubtle,
        type: BottomNavigationBarType.fixed,
        elevation: 0,
        selectedLabelStyle: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
        unselectedLabelStyle: TextStyle(fontSize: 11),
      ),
      cardTheme: CardThemeData(
        color: surfaceContainer,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceContainerHigh,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: const BorderSide(color: primary, width: 1.5),
        ),
        hintStyle: TextStyle(color: onBackgroundSubtle),
      ),
      // Every button is a pill and carries the theme font. (A `textStyle`
      // without a family replaces the themed one outright, which drops the
      // label back to the platform font.)
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: primary,
          foregroundColor: Colors.white,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          shape: const StadiumBorder(),
          textStyle: buttonTextStyle,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: primary,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          shape: const StadiumBorder(),
          textStyle: buttonTextStyle,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: onBackground,
          side: BorderSide(color: onBackground.withValues(alpha: 0.28)),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          shape: const StadiumBorder(),
          textStyle: buttonTextStyle,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: primaryLight,
          shape: const StadiumBorder(),
          textStyle: buttonTextStyle.copyWith(fontSize: 14),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) =>
                states.contains(WidgetState.selected)
                    ? onBackground
                    : Colors.transparent,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) =>
                states.contains(WidgetState.selected)
                    ? background
                    : onBackgroundMuted,
          ),
          side: WidgetStatePropertyAll(BorderSide(color: glassBorder)),
          textStyle: WidgetStatePropertyAll(
            buttonTextStyle.copyWith(fontSize: 13),
          ),
        ),
      ),
      iconTheme: const IconThemeData(color: onBackground, size: 24),
      dividerTheme: const DividerThemeData(color: divider, thickness: 0.5),
      sliderTheme: SliderThemeData(
        activeTrackColor: primary,
        inactiveTrackColor: surfaceContainerHighest,
        thumbColor: Colors.white,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        trackHeight: 3,
        overlayColor: primary.withValues(alpha: 0.15),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: surfaceContainerHighest,
        contentTextStyle: GoogleFonts.inter(color: onBackground, fontSize: 14),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
        ),
        behavior: SnackBarBehavior.floating,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusXLarge),
        ),
        titleTextStyle: textTheme.headlineSmall?.copyWith(
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: textTheme.bodyMedium,
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: surfaceContainer,
        modalBackgroundColor: surfaceContainer,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(radiusXLarge),
          ),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          side: BorderSide(color: glassBorder),
        ),
        textStyle: textTheme.bodyLarge?.copyWith(fontSize: 14),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.selected)
                  ? Colors.white
                  : onBackgroundMuted,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) =>
              states.contains(WidgetState.selected)
                  ? primary
                  : surfaceContainerHighest,
        ),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: primary,
        linearTrackColor: glassFillStrong,
        circularTrackColor: Colors.transparent,
      ),
      chipTheme: ChipThemeData(
        backgroundColor: glassFill,
        side: BorderSide.none,
        shape: const StadiumBorder(),
        labelStyle: textTheme.labelMedium,
      ),
      listTileTheme: const ListTileThemeData(
        iconColor: onBackgroundMuted,
        textColor: onBackground,
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        textStyle: GoogleFonts.inter(color: onBackground, fontSize: 12),
        waitDuration: const Duration(milliseconds: 500),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(
          onBackground.withValues(alpha: 0.22),
        ),
        radius: const Radius.circular(4),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: primary,
        selectionColor: primary.withValues(alpha: 0.35),
        selectionHandleColor: primary,
      ),
    );
  }
}
