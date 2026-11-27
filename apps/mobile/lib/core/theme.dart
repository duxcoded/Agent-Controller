import 'package:flutter/material.dart';

/// Kept for callers that referenced the old seed.
const syncGreen = Color(0xff0A7F56);

/// Font families bundled in assets/fonts (OFL).
const sansFamily = 'PlusJakartaSans';
const monoFamily = 'JetBrainsMono';

/// Warm, rose-tinted neutrals with ink text. Colour roles carry meaning:
/// primary = running (green), tertiary = needs you (orange), error = failed
/// (red), secondary = idle (slate). Ink (onSurface) is the action colour.
ColorScheme _scheme(Brightness b) => b == Brightness.dark
    ? const ColorScheme(
        brightness: Brightness.dark,
        primary: Color(0xff3CCB93), onPrimary: Color(0xff04140D),
        primaryContainer: Color(0xff12362A), onPrimaryContainer: Color(0xff8FE8C3),
        secondary: Color(0xffA39CB0), onSecondary: Color(0xff121014),
        secondaryContainer: Color(0xff2A2630), onSecondaryContainer: Color(0xffD8D2E0),
        tertiary: Color(0xffFF9A4D), onTertiary: Color(0xff241002),
        tertiaryContainer: Color(0xff3A2414), onTertiaryContainer: Color(0xffFFC79C),
        error: Color(0xffFF6B6B), onError: Color(0xff2A0606),
        errorContainer: Color(0xff3A1517), onErrorContainer: Color(0xffFFB3B3),
        surface: Color(0xff121014), onSurface: Color(0xffF0ECF2),
        onSurfaceVariant: Color(0xffA9A2AD),
        surfaceContainerLowest: Color(0xff0D0B0F), surfaceContainerLow: Color(0xff18151B),
        surfaceContainer: Color(0xff1D1A20), surfaceContainerHigh: Color(0xff242127),
        surfaceContainerHighest: Color(0xff2C2831),
        outline: Color(0xff4A4450), outlineVariant: Color(0xff2E2A31),
        inverseSurface: Color(0xffF0ECF2), onInverseSurface: Color(0xff121014), inversePrimary: Color(0xff0A7F56),
        shadow: Colors.black, scrim: Colors.black, surfaceTint: Colors.transparent,
      )
    : const ColorScheme(
        brightness: Brightness.light,
        primary: Color(0xff0A7F56), onPrimary: Colors.white,
        primaryContainer: Color(0xffD7F0E5), onPrimaryContainer: Color(0xff053B28),
        secondary: Color(0xff6A6475), onSecondary: Colors.white,
        secondaryContainer: Color(0xffECE8EB), onSecondaryContainer: Color(0xff2A2530),
        tertiary: Color(0xffC2570C), onTertiary: Colors.white,
        tertiaryContainer: Color(0xffFBEDE3), onTertiaryContainer: Color(0xff4A1D02),
        error: Color(0xffC8282F), onError: Colors.white,
        errorContainer: Color(0xffFBE4E5), onErrorContainer: Color(0xff5E0E12),
        surface: Color(0xffF3F0F2), onSurface: Color(0xff1A1620),
        onSurfaceVariant: Color(0xff57515C),
        surfaceContainerLowest: Colors.white, surfaceContainerLow: Color(0xffF8F6F7),
        surfaceContainer: Colors.white, surfaceContainerHigh: Color(0xffECE8EB),
        surfaceContainerHighest: Color(0xffE4DEE2),
        outline: Color(0xffC9C1C7), outlineVariant: Color(0xffE4DEE2),
        inverseSurface: Color(0xff1A1620), onInverseSurface: Color(0xffF3F0F2), inversePrimary: Color(0xff3CCB93),
        shadow: Colors.black, scrim: Colors.black, surfaceTint: Colors.transparent,
      );

/// Pygg-specific colours: the Home status band fills and the floating menu.
@immutable
class PyggColors extends ThemeExtension<PyggColors> {
  const PyggColors({required this.quiet,required this.running,required this.waiting,required this.offline,
    required this.navBackground,required this.navBorder,required this.navSelected,required this.onNavSelected});
  /// Band fills. White text passes 4.5:1 on each.
  final Color quiet,running,waiting,offline;
  final Color navBackground,navBorder,navSelected,onNavSelected;
  static const light=PyggColors(quiet:Color(0xffC9365F),running:Color(0xff0A7553),waiting:Color(0xffB34A00),offline:Color(0xff4B4652),
    navBackground:Colors.white,navBorder:Color(0xffE4DEE2),navSelected:Color(0xff1A1620),onNavSelected:Color(0xffF3F0F2));
  static const dark=PyggColors(quiet:Color(0xffB02E54),running:Color(0xff0A6A4B),waiting:Color(0xff9E4200),offline:Color(0xff3E3A45),
    navBackground:Color(0xff26222A),navBorder:Color(0xff3A353E),navSelected:Color(0xffF0ECF2),onNavSelected:Color(0xff121014));
  static PyggColors of(BuildContext context)=>Theme.of(context).extension<PyggColors>()??light;
  @override
  PyggColors copyWith()=>this;
  @override
  PyggColors lerp(ThemeExtension<PyggColors>? other,double t){
    if(other is! PyggColors)return this;
    Color l(Color a,Color b)=>Color.lerp(a,b,t)!;
    return PyggColors(quiet:l(quiet,other.quiet),running:l(running,other.running),waiting:l(waiting,other.waiting),offline:l(offline,other.offline),
      navBackground:l(navBackground,other.navBackground),navBorder:l(navBorder,other.navBorder),navSelected:l(navSelected,other.navSelected),onNavSelected:l(onNavSelected,other.onNavSelected));
  }
}

ThemeData syncTheme(Brightness brightness) {
  final colors = _scheme(brightness);
  final base = ThemeData(useMaterial3: true, brightness: brightness, colorScheme: colors, fontFamily: sansFamily);
  final text = base.textTheme.copyWith(
    headlineMedium: base.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.8),
    headlineSmall: base.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.5),
    titleLarge: base.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.3),
    titleMedium: base.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.2),
    titleSmall: base.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
    labelLarge: base.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
  ).apply(bodyColor: colors.onSurface, displayColor: colors.onSurface);
  final border = BorderSide(color: colors.outlineVariant);
  final round = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
  return base.copyWith(
    textTheme: text,
    extensions: [brightness == Brightness.dark ? PyggColors.dark : PyggColors.light],
    scaffoldBackgroundColor: colors.surface,
    splashFactory: NoSplash.splashFactory,
    highlightColor: colors.onSurface.withValues(alpha: 0.05),
    hoverColor: colors.onSurface.withValues(alpha: 0.04),
    dividerTheme: DividerThemeData(color: colors.outlineVariant, thickness: 1, space: 1),
    appBarTheme: AppBarTheme(backgroundColor: colors.surface, foregroundColor: colors.onSurface, elevation: 0, scrolledUnderElevation: 0, centerTitle: false, surfaceTintColor: Colors.transparent,
      titleTextStyle: text.titleLarge),
    navigationRailTheme: NavigationRailThemeData(backgroundColor: colors.surface, indicatorColor: colors.onSurface),
    inputDecorationTheme: InputDecorationTheme(
      filled: true, fillColor: colors.surfaceContainer,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: border),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: border),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: colors.onSurface, width: 1.5)),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: colors.surfaceContainer, selectedColor: colors.onSurface.withValues(alpha: .08), side: border,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      labelStyle: text.labelLarge?.copyWith(color: colors.onSurface),
    ),
    // Ink is the action colour; green stays reserved for "running".
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(minimumSize: const Size(0, 48), shape: round, textStyle: text.labelLarge,
      backgroundColor: colors.onSurface, foregroundColor: colors.surface)),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48), side: BorderSide.none, shape: round,
      backgroundColor: colors.surfaceContainerHigh, foregroundColor: colors.onSurface, textStyle: text.labelLarge)),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: colors.onSurface, textStyle: text.labelLarge)),
    segmentedButtonTheme: SegmentedButtonThemeData(style: SegmentedButton.styleFrom(side: border, selectedBackgroundColor: colors.onSurface, selectedForegroundColor: colors.surface)),
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? colors.primary : colors.surfaceContainerHighest),
      thumbColor: const WidgetStatePropertyAll(Colors.white),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent)),
    tabBarTheme: TabBarThemeData(labelColor: colors.onSurface, unselectedLabelColor: colors.onSurfaceVariant, indicatorColor: colors.onSurface,
      dividerColor: colors.outlineVariant, labelStyle: text.titleSmall, unselectedLabelStyle: text.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
    bottomSheetTheme: BottomSheetThemeData(backgroundColor: colors.surfaceContainer, surfaceTintColor: Colors.transparent),
    snackBarTheme: SnackBarThemeData(behavior: SnackBarBehavior.floating, backgroundColor: colors.inverseSurface, contentTextStyle: text.bodyMedium?.copyWith(color: colors.onInverseSurface)),
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
    }),
  );
}
