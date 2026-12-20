import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/catalog_backdrop.dart';
import 'package:sableen/design.dart';

void main() {
  test('Video controls stay readable over a white frame in both themes', () {
    for (final brightness in Brightness.values) {
      for (final palette in Palette.values) {
        final colors = theaterTheme(brightness, null, palette).colorScheme;
        final background = Color.alphaBlend(colors.mediaControl, Colors.white);
        final contrast =
            (colors.onMedia.computeLuminance() + .05) /
            (background.computeLuminance() + .05);
        expect(
          contrast,
          greaterThanOrEqualTo(4.5),
          reason: '$brightness $palette',
        );
      }
    }
  });

  test('Theme opts into Material 3 Expressive widgets and motion', () {
    final theme = theaterTheme(Brightness.light, null, Palette.monet);
    expect(theme.colorScheme.brightness, Brightness.light);
    expect(theme.filledButtonTheme.variant, StyleVariant.material3Expressive);
    expect(theme.elevatedButtonTheme.variant, StyleVariant.material3Expressive);
    expect(theme.iconButtonTheme.variant, StyleVariant.material3Expressive);
    expect(theme.outlinedButtonTheme.variant, StyleVariant.material3Expressive);
    expect(theme.filledButtonTheme.style?.shape?.resolve({}), isNull);
    expect(theme.elevatedButtonTheme.style?.shape?.resolve({}), isNull);
    expect(theme.outlinedButtonTheme.style?.shape?.resolve({}), isNull);
    expect(
      theme.pageTransitionsTheme.builders[TargetPlatform.android],
      isA<PredictiveBackPageTransitionsBuilder>(),
    );
    expect(
      theme.pageTransitionsTheme.builders[TargetPlatform.windows],
      isA<FadeForwardsPageTransitionsBuilder>(),
    );
  });

  test(
    'Locale resolution honors the system language order and Chinese script',
    () {
      expect(resolveAppLocale(const [Locale('en', 'GB'), hant]), english);
      expect(resolveAppLocale(const [Locale('fr'), Locale('zh', 'HK')]), hant);
      expect(resolveAppLocale(const [hans, english]), hans);
      expect(resolveAppLocale(const [Locale('fr')]), hans);
    },
  );

  test('Bundled typography provides Han fallback and system mode uses platform defaults', () {
    final bundled = theaterTheme(Brightness.light, null, Palette.monet);
    final system = theaterTheme(
      Brightness.light,
      null,
      Palette.monet,
      typography: AppTypography.system,
    );
    expect(bundled.textTheme.bodyLarge?.fontFamily, 'GoogleSans');
    expect(bundled.textTheme.bodyLarge?.fontFamilyFallback, ['HarmonyOSSans']);
    expect(system.textTheme.bodyLarge?.fontFamily, isNot('GoogleSans'));
    expect(
      system.textTheme.bodyLarge?.fontFamilyFallback ?? [],
      isNot(contains('HarmonyOSSans')),
    );
  });

  testWidgets(
    'Backdrop moves in AMOLED and stops when reduced motion is enabled',
    (tester) async {
      Widget backdrop(bool reduced) => MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: const Scaffold(body: CatalogBackdrop(palette: Palette.amoled)),
        ),
      );

      await tester.pumpWidget(backdrop(false));
      await tester.pump(const Duration(seconds: 1));
      final shapes = find.descendant(
        of: find.byType(CatalogBackdrop),
        matching: find.byType(CustomPaint),
      );
      expect(shapes, findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isTrue);

      await tester.pumpWidget(backdrop(true));
      await tester.pumpAndSettle();
      expect(shapes, findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    },
  );

  testWidgets('Expressive chips and segmented buttons keep labels readable', (
    tester,
  ) async {
    final theme = theaterTheme(Brightness.light, null, Palette.monet);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Column(
            children: [
              ChoiceChip(
                label: const Text('未选中'),
                selected: false,
                onSelected: (_) {},
              ),
              ChoiceChip(
                label: const Text('已选中'),
                selected: true,
                onSelected: (_) {},
              ),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'a', label: Text('分段甲')),
                  ButtonSegment(value: 'b', label: Text('分段乙')),
                ],
                selected: const {'a'},
                onSelectionChanged: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    Color labelColor(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
      final color = paragraph.text.style?.color;
      expect(color, isNotNull, reason: '$text label has no color');
      return color!;
    }

    final surface = theme.colorScheme.surface;
    for (final text in ['未选中', '已选中', '分段甲', '分段乙']) {
      final color = labelColor(text);
      expect(color.a, greaterThan(0.5), reason: '$text label is translucent');
      expect(
        (color.computeLuminance() - surface.computeLuminance()).abs(),
        greaterThan(0.08),
        reason: '$text label blends into the surface',
      );
    }
  });
}
