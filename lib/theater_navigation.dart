import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'updates/about.dart';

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
    final material = MediaQuery.highContrastOf(context) ? Glass.solid : mode;
    final dark = colors.brightness == Brightness.dark;
    final glass = material == Glass.liquid || material == Glass.aero;
    final foreground = glass ? colors.onSurface : colors.onSurfaceVariant;
    final (indicatorFill, selectedIconColor) = switch (material) {
      Glass.aero =>
        dark
            ? (const Color(0xff234762), const Color(0xffe2f3ff))
            : (const Color(0xffd2ebff), const Color(0xff16364f)),
      Glass.liquid => (
        colors.secondaryContainer.withValues(alpha: .80),
        colors.onSecondaryContainer,
      ),
      Glass.blur ||
      Glass.solid => (colors.secondaryContainer, colors.onSecondaryContainer),
    };
    final indicator = material == Glass.aero
        ? RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
              color: dark ? const Color(0xff648eab) : const Color(0xff85b2d1),
            ),
          )
        : StadiumBorder(
            side: material == Glass.liquid
                ? BorderSide(
                    color: colors.onSecondaryContainer.withValues(alpha: .15),
                  )
                : BorderSide.none,
          );
    final theme = NavigationBarTheme.of(context).copyWith(
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return Theme.of(context).textTheme.labelMedium?.copyWith(
          color: selected ? colors.onSurface : foreground,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          letterSpacing: 0,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 24,
          color: states.contains(WidgetState.selected)
              ? selectedIconColor
              : foreground,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SizedBox(
          width: double.infinity,
          height: _height(context),
          child: _NavigationSurface(
            material: material,
            colors: colors,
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
                indicatorColor: indicatorFill,
                indicatorShape: indicator,
                labelPadding: const EdgeInsets.only(top: 3),
                animationDuration: TheaterMotion.duration(
                  context,
                  Durations.short4,
                ),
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
                    icon: const SettingsIcon(Icons.settings_outlined),
                    selectedIcon: const SettingsIcon(Icons.settings_rounded),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavigationSurface extends StatelessWidget {
  const _NavigationSurface({
    required this.material,
    required this.colors,
    required this.child,
  });

  final Glass material;
  final ColorScheme colors;
  final Widget child;

  // These filters are supported by Flutter's raster backends without a custom
  // fragment program. The affine transform expands the live backdrop from its
  // center before the blur softens it, leaving labels and icons unscaled.
  ImageFilterConfig _backdrop(Size size) {
    const frost = ImageFilterConfig.blur(sigmaX: 13, sigmaY: 13, bounded: true);
    if (material != Glass.liquid) return frost;

    final magnification = Matrix4.diagonal3Values(1.045, 1.12, 1)
      ..setTranslationRaw(-size.width * .0225, -size.height * .06, 0);
    return ImageFilterConfig.compose(
      inner: ImageFilterConfig(ui.ImageFilter.matrix(magnification.storage)),
      outer: const ImageFilterConfig.compose(
        inner: ImageFilterConfig.blur(sigmaX: 6, sigmaY: 6, bounded: true),
        outer: ImageFilterConfig(
          ui.ColorFilter.matrix([
            1.17,
            -.15,
            -.02,
            0,
            0,
            -.05,
            1.07,
            -.02,
            0,
            0,
            -.05,
            -.15,
            1.20,
            0,
            0,
            0,
            0,
            0,
            1,
            0,
          ]),
        ),
      ),
    );
  }

  BoxDecoration _tint(bool dark) {
    final surface = colors.surface;
    switch (material) {
      case Glass.solid:
        return BoxDecoration(color: colors.surfaceContainerHigh);
      case Glass.blur:
        return BoxDecoration(
          color: surface.withValues(alpha: dark ? .80 : .75),
        );
      case Glass.liquid:
        return BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              surface.withValues(alpha: .56),
              surface.withValues(alpha: .62),
              surface.withValues(alpha: dark ? .81 : .79),
            ],
            stops: const [0, .42, 1],
          ),
        );
      case Glass.aero:
        final blue = Color.lerp(
          surface,
          dark ? const Color(0xff244963) : const Color(0xffc9e5fa),
          dark ? .38 : .59,
        )!;
        final gleam = Color.lerp(blue, Colors.white, dark ? .21 : .87)!;
        return BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              gleam.withValues(alpha: .84),
              gleam.withValues(alpha: .78),
              blue.withValues(alpha: .72),
              Color.lerp(blue, surface, .62)!.withValues(alpha: .85),
            ],
            stops: const [0, .43, .45, 1],
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = colors.brightness == Brightness.dark;
    final radius = BorderRadius.circular(material == Glass.aero ? 18 : 999);
    final panel = DecoratedBox(decoration: _tint(dark), child: child);
    return CustomPaint(
      foregroundPainter: _GlassRim(material, radius, colors),
      child: ClipRRect(
        borderRadius: radius,
        child: material == Glass.solid
            ? panel
            : LayoutBuilder(
                builder: (context, constraints) => BackdropFilter(
                  filterConfig: _backdrop(constraints.biggest),
                  child: panel,
                ),
              ),
      ),
    );
  }
}

class _GlassRim extends CustomPainter {
  const _GlassRim(this.material, this.radius, this.colors);

  final Glass material;
  final BorderRadius radius;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final dark = colors.brightness == Brightness.dark;
    final outer = radius.toRRect(bounds).scaleRadii();
    final paint = Paint()..style = PaintingStyle.stroke;
    if (material == Glass.solid || material == Glass.blur) {
      paint.color = colors.outlineVariant;
      canvas.drawRRect(outer.deflate(.5), paint);
      return;
    }

    if (material == Glass.aero) {
      final edge = dark ? const Color(0xff0b1f30) : const Color(0xff517691);
      paint.color = edge.withValues(alpha: .79);
      canvas.drawRRect(outer.deflate(.5), paint);
      paint.shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Colors.white.withValues(alpha: dark ? .64 : .94),
          Colors.white.withValues(alpha: .17),
          const Color(0xffa1dbff).withValues(alpha: dark ? .62 : .85),
        ],
        stops: const [0, .57, 1],
      ).createShader(bounds);
      canvas.drawRRect(outer.deflate(1.5), paint);
      return;
    }

    paint
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Colors.white.withValues(alpha: dark ? .72 : .97),
          colors.outline.withValues(alpha: .25),
          Colors.white.withValues(alpha: dark ? .60 : .90),
        ],
        stops: const [0, .53, 1],
      ).createShader(bounds);
    canvas.drawRRect(outer.deflate(.6), paint);
    paint
      ..strokeWidth = 2
      ..shader = RadialGradient(
        center: const Alignment(-.76, -.84),
        radius: .97,
        colors: [
          Colors.white.withValues(alpha: dark ? .44 : .70),
          Colors.transparent,
        ],
      ).createShader(bounds);
    canvas.drawRRect(outer.deflate(2.4), paint);
  }

  @override
  bool shouldRepaint(_GlassRim old) =>
      old.material != material || old.radius != radius || old.colors != colors;
}
