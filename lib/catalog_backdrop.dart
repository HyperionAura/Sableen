import 'package:material_ui/material_ui.dart';

import 'design.dart';

class CatalogBackdrop extends StatelessWidget {
  const CatalogBackdrop({super.key, required this.palette});

  final Palette palette;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (MediaQuery.highContrastOf(context) || palette == Palette.amoled) {
      return ColoredBox(color: colors.surface);
    }
    return RepaintBoundary(child: CustomPaint(painter: _BackdropPaint(colors)));
  }
}

class _BackdropPaint extends CustomPainter {
  const _BackdropPaint(this.colors);

  final ColorScheme colors;
  static final _primary = MaterialShapeBorder(shape: MaterialShapes.clamShell);
  static final _accent = MaterialShapeBorder(
    shape: MaterialShapes.cookie9Sided,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final dark = colors.brightness == Brightness.dark;
    final wash = Color.alphaBlend(
      colors.primaryContainer.withValues(alpha: dark ? .28 : .37),
      colors.surfaceContainerHigh,
    );
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [wash, colors.surfaceContainerLow, colors.surface],
          stops: const [0, .36, .72],
        ).createShader(bounds),
    );
    final edge = size.width.clamp(280.0, 940.0);
    canvas.drawPath(
      _primary.getOuterPath(
        Rect.fromLTWH(-edge * .34, -edge * .55, edge, edge),
      ),
      Paint()..color = colors.primary.withValues(alpha: dark ? .07 : .055),
    );
    canvas.drawPath(
      _accent.getOuterPath(
        Rect.fromLTWH(
          size.width - edge * .35,
          -edge * .19,
          edge * .65,
          edge * .65,
        ),
      ),
      Paint()..color = colors.tertiary.withValues(alpha: dark ? .085 : .07),
    );
  }

  @override
  bool shouldRepaint(_BackdropPaint oldDelegate) =>
      oldDelegate.colors != colors;
}
