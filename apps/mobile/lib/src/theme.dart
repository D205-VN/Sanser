import 'package:flutter/material.dart';
import 'design_tokens.dart';

/// Second stop of the brand gradient; the first is [SanserTokens.accent].
const sanserViolet = Color(0xffb59cff);
const sanserAccentGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [SanserTokens.accent, sanserViolet],
);

/// Frosted layers shared by the glass screens.
const sanserGlass = Color(0x14ffffff);
const sanserGlassStrong = Color(0xcc1a1e27);
const sanserGlassBorder = Color(0x1fffffff);

/// Disabled controls: a flat, clearly inactive grey on the glass cards.
const sanserDisabled = Color(0x14ffffff);

/// Deep navy backdrop with soft teal and violet light, drawn behind every
/// page so the translucent cards read as glass.
const sanserBackdrop = BoxDecoration(
  gradient: LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xff10182a), Color(0xff0d1118), Color(0xff161226)],
    stops: [0, .55, 1],
  ),
);

ThemeData sanserTheme() {
  const t = 14.0;
  final outline = OutlineInputBorder(
    borderRadius: BorderRadius.circular(t),
    borderSide: const BorderSide(color: SanserTokens.borderStrong),
  );
  return ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    scaffoldBackgroundColor: Colors.transparent,
    colorScheme: const ColorScheme.dark(
      primary: SanserTokens.accent,
      onPrimary: SanserTokens.onAccent,
      secondary: SanserTokens.success,
      secondaryContainer: SanserTokens.selected,
      onSecondaryContainer: SanserTokens.accent,
      surface: SanserTokens.surface,
      onSurface: SanserTokens.text,
      onSurfaceVariant: SanserTokens.muted,
      error: SanserTokens.danger,
      outline: SanserTokens.borderStrong,
      outlineVariant: SanserTokens.border,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: SanserTokens.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleTextStyle: TextStyle(
        fontSize: 22,
        fontWeight: FontWeight.w800,
        color: SanserTokens.text,
      ),
    ),
    textTheme: const TextTheme(
      headlineMedium: TextStyle(
        fontSize: 28,
        fontWeight: FontWeight.w700,
        letterSpacing: -.6,
        color: SanserTokens.text,
      ),
      titleLarge: TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: -.3,
        color: SanserTokens.text,
      ),
      bodyMedium: TextStyle(
        fontSize: 15,
        height: 1.45,
        color: SanserTokens.text,
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: SanserTokens.border,
      thickness: 1,
      space: 1,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: SanserTokens.raised.withValues(alpha: .86),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: outline,
      enabledBorder: outline,
      focusedBorder: outline.copyWith(
        borderSide: const BorderSide(color: SanserTokens.accent, width: 2),
      ),
    ),
    cardTheme: CardThemeData(
      color: sanserGlass,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: const BorderSide(color: sanserGlassBorder),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, SanserTokens.touchTarget),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        disabledBackgroundColor: sanserDisabled,
        disabledForegroundColor: SanserTokens.mutedLow,
        shape: const StadiumBorder(),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(44, SanserTokens.touchTarget),
        side: const BorderSide(color: sanserGlassBorder),
        backgroundColor: sanserGlass,
        shape: const StadiumBorder(),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size.square(SanserTokens.touchTarget),
        foregroundColor: SanserTokens.textSoft,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(t)),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      indicatorColor: SanserTokens.accent.withValues(alpha: .22),
      indicatorShape: const StadiumBorder(),
      height: 66,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: states.contains(WidgetState.selected)
              ? SanserTokens.accent
              : SanserTokens.muted,
        ),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          color: states.contains(WidgetState.selected)
              ? SanserTokens.accent
              : SanserTokens.muted,
        ),
      ),
    ),
    navigationRailTheme: const NavigationRailThemeData(
      backgroundColor: Colors.transparent,
      indicatorColor: Color(0x388ab4ff),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: sanserGlassStrong,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        side: const BorderSide(color: sanserGlassBorder),
      ),
    ),
  );
}
