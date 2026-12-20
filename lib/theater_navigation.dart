import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'design.dart';

class TheaterNavigation extends StatelessWidget {
  const TheaterNavigation({
    super.key,
    required this.mode,
    required this.index,
    required this.select,
  });

  final Glass mode;
  final int index;
  final ValueChanged<int> select;

  static double _height(BuildContext context) =>
      54 + MediaQuery.textScalerOf(context).scale(12);

  static double contentInset(BuildContext context) => _height(context) + 22;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final opaque = mode == Glass.solid || MediaQuery.highContrastOf(context);
    final dark = colors.brightness == Brightness.dark;
    final aero = mode == Glass.aero;
    final liquid = mode == Glass.liquid;
    final tint = Color.alphaBlend(
      colors.primary.withValues(alpha: aero ? .14 : .025),
      colors.surface,
    );
    final fill = opaque
        ? colors.surfaceContainerHigh
        : tint.withValues(alpha: liquid ? (dark ? .70 : .65) : .72);
    final theme = NavigationBarTheme.of(context).copyWith(
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return Theme.of(context).textTheme.labelMedium?.copyWith(
          color: selected ? colors.onSurface : colors.onSurfaceVariant,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          letterSpacing: 0,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 24,
          color: states.contains(WidgetState.selected)
              ? colors.onSecondaryContainer
              : colors.onSurfaceVariant,
        ),
      ),
    );
    final controls = DecoratedBox(
      decoration: BoxDecoration(
        color: (aero || liquid) && !opaque ? null : fill,
        gradient: (aero || liquid) && !opaque
            ? LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  if (aero)
                    Color.alphaBlend(
                      colors.onMedia.withValues(alpha: dark ? .18 : .35),
                      tint,
                    ).withValues(alpha: .8)
                  else
                    fill,
                  fill,
                  tint.withValues(alpha: dark ? .82 : .74),
                ],
                stops: const [0, .48, .73],
              )
            : null,
      ),
      child: NavigationBarTheme(
        data: theme,
        child: NavigationBar(
          selectedIndex: index,
          onDestinationSelected: (next) {
            selectionFeedback();
            select(next);
          },
          height: _height(context),
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          indicatorColor: colors.secondaryContainer,
          indicatorShape: const StadiumBorder(),
          labelPadding: const EdgeInsets.only(top: 3),
          animationDuration: TheaterMotion.duration(context, Durations.short4),
          destinations: [
            NavigationDestination(
              label: context.tr('剧场', '劇場', 'Theater'),
              icon: const Icon(Icons.movie_outlined),
              selectedIcon: const Icon(Icons.movie_rounded),
            ),
            NavigationDestination(
              label: context.tr('历史纪录', '歷史紀錄', 'History'),
              icon: const Icon(Icons.history_rounded),
            ),
            NavigationDestination(
              label: context.tr('收藏', '收藏', 'Favorites'),
              icon: const Icon(Icons.bookmarks_outlined),
              selectedIcon: const Icon(Icons.bookmarks_rounded),
            ),
            NavigationDestination(
              label: context.tr('设置', '設定', 'Settings'),
              icon: const Icon(Icons.settings_outlined),
              selectedIcon: const Icon(Icons.settings_rounded),
            ),
          ],
        ),
      ),
    );
    final blur = ImageFilterConfig.blur(
      sigmaX: liquid ? 10 : 12,
      sigmaY: liquid ? 10 : 12,
      bounded: true,
    );
    const saturation = ui.ColorFilter.matrix(<double>[
      1.16,
      -.14,
      -.02,
      0,
      0,
      -.04,
      1.06,
      -.02,
      0,
      0,
      -.04,
      -.14,
      1.18,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
    ]);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: CustomPaint(
          foregroundPainter: _GlassRim(
            opaque
                ? colors.outlineVariant
                : colors.outlineVariant.withValues(alpha: dark ? .76 : .58),
            opaque
                ? colors.outlineVariant
                : colors.shadow.withValues(alpha: dark ? .3 : .18),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: opaque
                ? controls
                : BackdropFilter(
                    filterConfig: liquid
                        ? ImageFilterConfig.compose(
                            inner: blur,
                            outer: const ImageFilterConfig(saturation),
                          )
                        : blur,
                    child: controls,
                  ),
          ),
        ),
      ),
    );
  }
}

class _GlassRim extends CustomPainter {
  const _GlassRim(this.light, this.shade);
  final Color light;
  final Color shade;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(.6);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [light, shade, light],
        stops: const [0, .58, 1],
      ).createShader(rect);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(rect.shortestSide / 2)),
      paint,
    );
  }

  @override
  bool shouldRepaint(_GlassRim old) => old.light != light || old.shade != shade;
}
