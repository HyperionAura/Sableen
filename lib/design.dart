import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'theater_motion.dart';

export 'theater_motion.dart';

enum Glass { solid, blur, liquid, aero }

enum Palette { dynamic, monet, amoled }

enum AppTypography { bundled, system }

const hans = Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans');
const hant = Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant');
const english = Locale('en');
const appLocales = [hans, hant, english];

// Material 3 Expressive corner sizes for cards, grouped rows and sheets.
abstract final class TheaterCorners {
  static const extraSmall = Radius.circular(4);
  static const large = Radius.circular(16);
  static const largeIncreased = Radius.circular(20);
  static const extraLarge = Radius.circular(28);
  static const panel = BorderRadius.all(largeIncreased);
}

Locale resolveAppLocale(List<Locale>? preferred) {
  for (final locale in preferred ?? const <Locale>[]) {
    if (locale.languageCode == 'en') return english;
    if (locale.languageCode != 'zh') continue;
    return switch (locale.scriptCode) {
      'Hant' => hant,
      'Hans' => hans,
      _ => const {'TW', 'HK', 'MO'}.contains(locale.countryCode) ? hant : hans,
    };
  }
  return hans;
}

extension AppText on BuildContext {
  String tr(String simplified, String traditional, String english) {
    final locale = Localizations.localeOf(this);
    if (locale.scriptCode == 'Hant') return traditional;
    return locale == const Locale('en') ? english : simplified;
  }
}

// Photos and video need light content over a dark scrim in either theme.
extension MediaColors on ColorScheme {
  Color get onMedia =>
      brightness == Brightness.dark ? onSurface : surfaceBright;
  Color get mediaControl => scrim.withValues(alpha: .68);
}

ButtonStyle glassIconStyle(
  BuildContext context, {
  Color? background,
  Color? foreground,
}) {
  final colors = Theme.of(context).colorScheme;
  final highContrast = MediaQuery.highContrastOf(context);
  return IconButton.styleFrom(
    backgroundColor:
        background ??
        (highContrast ? colors.surfaceContainerHigh : colors.mediaControl),
    foregroundColor:
        foreground ?? (highContrast ? colors.onSurface : colors.onMedia),
    fixedSize: const Size(48, 48),
    padding: EdgeInsets.zero,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.standard,
    animationDuration: TheaterMotion.duration(context, Durations.short3),
  );
}

Widget playerActionButton(
  BuildContext context, {
  required Widget icon,
  String? tooltip,
  VoidCallback? onPressed,
  bool selected = false,
  Color? background,
  Color? foreground,
}) => IconButton.filledTonal(
  tooltip: tooltip,
  onPressed: onPressed,
  isSelected: selected,
  iconSize: 20,
  icon: icon,
  style: glassIconStyle(
    context,
    background:
        background ??
        (selected ? Theme.of(context).colorScheme.secondaryContainer : null),
    foreground:
        foreground ??
        (selected ? Theme.of(context).colorScheme.onSecondaryContainer : null),
  ),
);

void selectionFeedback() {
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS)) {
    unawaited(HapticFeedback.selectionClick());
  }
}

ThemeData theaterTheme(
  Brightness brightness,
  ColorScheme? system,
  Palette mode, {
  Color? seed,
  AppTypography typography = AppTypography.bundled,
}) {
  final generated = ColorScheme.fromSeed(
    seedColor: seed ?? system?.primary ?? const Color(0xffa74055),
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.expressive,
  );
  var scheme = mode == Palette.dynamic ? system ?? generated : generated;
  if (mode == Palette.amoled && brightness == Brightness.dark) {
    scheme = scheme.copyWith(
      surface: Colors.black,
      surfaceContainerLowest: Colors.black,
    );
  }
  const rounded = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(TheaterCorners.large),
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    // Google Sans covers Latin and digits. Han glyphs resolve through the
    // HarmonyOS family, followed by Flutter's platform font fallback.
    fontFamily: typography == AppTypography.bundled ? 'GoogleSans' : null,
    fontFamilyFallback: typography == AppTypography.bundled
        ? const ['HarmonyOSSans']
        : null,
    visualDensity: VisualDensity.standard,
    splashFactory: InkSparkle.splashFactory,
    pageTransitionsTheme: PageTransitionsTheme(
      builders: {
        for (final platform in TargetPlatform.values)
          platform: platform == TargetPlatform.android
              ? const PredictiveBackPageTransitionsBuilder()
              : const FadeForwardsPageTransitionsBuilder(),
      },
    ),
    filledButtonTheme: FilledButtonThemeData(
      variant: StyleVariant.material3Expressive,
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 48),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
        animationDuration: Durations.short4,
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      variant: StyleVariant.material3Expressive,
      style: ElevatedButton.styleFrom(
        minimumSize: const Size(64, 48),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
        animationDuration: Durations.short4,
      ),
    ),
    iconButtonTheme: const IconButtonThemeData(
      variant: StyleVariant.material3Expressive,
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      variant: StyleVariant.material3Expressive,
      style: OutlinedButton.styleFrom(
        foregroundColor: scheme.primary,
        side: BorderSide(color: scheme.outline),
        minimumSize: const Size(64, 48),
        animationDuration: Durations.short4,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: scheme.primary,
        shape: const StadiumBorder(),
        animationDuration: Durations.short4,
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        side: WidgetStatePropertyAll(BorderSide(color: scheme.outlineVariant)),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.onSecondaryContainer
              : scheme.onSurface,
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.secondaryContainer
              : scheme.surfaceContainerLow,
        ),
        textStyle: const WidgetStatePropertyAll(
          TextStyle(fontWeight: FontWeight.w500),
        ),
      ),
    ),
    // ignore: deprecated_member_use
    sliderTheme: const SliderThemeData(year2023: false),
    // ignore: deprecated_member_use
    progressIndicatorTheme: const ProgressIndicatorThemeData(year2023: false),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: TheaterCorners.panel,
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .45)),
      ),
    ),
    listTileTheme: ListTileThemeData(
      shape: rounded,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      minVerticalPadding: 10,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(borderRadius: TheaterCorners.panel),
    ),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: BorderSide(color: scheme.outlineVariant),
      backgroundColor: scheme.surfaceContainer,
      selectedColor: scheme.secondaryContainer,
      secondarySelectedColor: scheme.secondaryContainer,
      labelStyle: TextStyle(
        color: scheme.onSurfaceVariant,
        fontWeight: FontWeight.w600,
      ),
      secondaryLabelStyle: TextStyle(
        color: scheme.onSecondaryContainer,
        fontWeight: FontWeight.w700,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 72,
      elevation: 0,
      backgroundColor: scheme.surfaceContainer,
      indicatorColor: scheme.secondaryContainer,
      indicatorShape: const StadiumBorder(),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: rounded,
      backgroundColor: scheme.inverseSurface,
      contentTextStyle: TextStyle(color: scheme.onInverseSurface),
    ),
    dialogTheme: DialogThemeData(
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(TheaterCorners.extraLarge),
      ),
      backgroundColor: scheme.surfaceContainerHigh,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: TheaterCorners.extraLarge),
      ),
      clipBehavior: Clip.antiAlias,
      showDragHandle: true,
    ),
    searchBarTheme: SearchBarThemeData(
      elevation: const WidgetStatePropertyAll(0),
      backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
      shape: const WidgetStatePropertyAll(StadiumBorder()),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 18, vertical: 4),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainer,
      border: const OutlineInputBorder(
        borderRadius: BorderRadius.all(TheaterCorners.large),
        borderSide: BorderSide.none,
      ),
    ),
  );
}
