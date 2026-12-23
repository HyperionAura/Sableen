import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'design.dart';

class NavigationGlass extends StatelessWidget {
  const NavigationGlass({
    super.key,
    required this.material,
    required this.child,
  });

  final Glass material;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final radius = BorderRadius.circular(material == Glass.aero ? 17 : 999);
    final surface = colors.surface;
    final aero = Color.lerp(
      surface,
      dark ? const Color(0xff244864) : const Color(0xffd4ebf9),
      dark ? .36 : .56,
    )!;
    final gradient = switch (material) {
      Glass.solid || Glass.blur => null,
      Glass.liquid => LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          surface.withValues(alpha: dark ? .63 : .65),
          surface.withValues(alpha: dark ? .75 : .69),
          surface.withValues(alpha: dark ? .84 : .78),
        ],
        stops: const [0, .54, 1],
      ),
      Glass.aero => LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color.lerp(
            aero,
            Colors.white,
            dark ? .27 : .84,
          )!.withValues(alpha: .82),
          Color.lerp(
            aero,
            Colors.white,
            dark ? .12 : .46,
          )!.withValues(alpha: .64),
          aero.withValues(alpha: dark ? .77 : .82),
          Color.lerp(aero, surface, .5)!.withValues(alpha: .80),
        ],
        stops: const [0, .42, .45, 1],
      ),
    };
    final fill = switch (material) {
      Glass.solid => colors.surfaceContainerHigh,
      Glass.blur => surface.withValues(alpha: dark ? .80 : .75),
      Glass.liquid || Glass.aero => null,
    };
    final panel = DecoratedBox(
      decoration: BoxDecoration(color: fill, gradient: gradient),
      child: child,
    );
    final content = switch (material) {
      Glass.solid => panel,
      Glass.liquid when ui.ImageFilter.isShaderFilterSupported =>
        _LiquidBackdrop(child: panel),
      _ => BackdropFilter(filterConfig: _glassBlur(material), child: panel),
    };
    return CustomPaint(
      foregroundPainter: _GlassEdge(material, radius, colors),
      child: ClipRRect(borderRadius: radius, child: content),
    );
  }
}

ImageFilterConfig _glassBlur(Glass material) {
  final sigma = switch (material) {
    Glass.liquid => 7.0,
    Glass.aero => 13.0,
    _ => 11.0,
  };
  final blur = ImageFilterConfig.blur(
    sigmaX: sigma,
    sigmaY: sigma,
    bounded: true,
  );
  if (material != Glass.liquid) return blur;
  const saturation = ui.ColorFilter.matrix([
    1.18,
    -.15,
    -.03,
    0,
    0,
    -.05,
    1.08,
    -.03,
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
  ]);
  return ImageFilterConfig.compose(
    inner: blur,
    outer: const ImageFilterConfig(saturation),
  );
}

class _LiquidBackdrop extends StatefulWidget {
  const _LiquidBackdrop({required this.child});

  final Widget child;

  @override
  State<_LiquidBackdrop> createState() => _LiquidBackdropState();
}

class _LiquidBackdropState extends State<_LiquidBackdrop> {
  static final _program = ui.FragmentProgram.fromAsset(
    'shaders/liquid_glass.frag',
  );
  ui.FragmentShader? _shader;
  ImageFilterConfig? _filter;

  @override
  void initState() {
    super.initState();
    _loadFilter();
  }

  Future<void> _loadFilter() async {
    try {
      final program = await _program;
      if (!mounted) return;
      final shader = program.fragmentShader();
      try {
        final filter = ImageFilterConfig(
          ui.ImageFilter.shader(shader, filterQuality: ui.FilterQuality.low),
        );
        setState(() {
          _filter = filter;
          _shader = shader;
        });
      } on Object {
        shader.dispose();
        rethrow;
      }
    } on Object catch (error) {
      debugPrint('Liquid Glass is using backdrop blur: $error');
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BackdropFilter(
    filterConfig: _filter ?? _glassBlur(Glass.liquid),
    child: widget.child,
  );
}

class _GlassEdge extends CustomPainter {
  const _GlassEdge(this.material, this.radius, this.colors);

  final Glass material;
  final BorderRadius radius;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final shape = radius.toRRect(rect);
    final dark = colors.brightness == Brightness.dark;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    if (material == Glass.solid || material == Glass.blur) {
      canvas.drawRRect(shape.deflate(.5), paint..color = colors.outlineVariant);
      return;
    }

    final aero = material == Glass.aero;
    final outline = Path()..addRRect(shape);
    final outside = Path.combine(
      PathOperation.difference,
      Path()..addRect(rect.inflate(24)),
      outline,
    );
    canvas.save();
    canvas.clipPath(outside);
    canvas.drawShadow(
      outline,
      colors.shadow.withValues(alpha: dark ? .42 : .25),
      aero ? 6 : 9,
      false,
    );
    canvas.restore();
    canvas.drawRRect(
      shape.deflate(.5),
      paint..color = colors.shadow.withValues(alpha: dark ? .80 : .39),
    );
    final light = Colors.white.withValues(
      alpha: aero
          ? .88
          : dark
          ? .56
          : .96,
    );
    final dim = Colors.white.withValues(alpha: aero ? .22 : .09);
    final gleam = LinearGradient(
      begin: aero ? Alignment.topCenter : Alignment.topLeft,
      end: aero ? Alignment.bottomCenter : Alignment.bottomRight,
      colors: [
        light,
        dim,
        light.withValues(alpha: aero ? .32 : .52),
      ],
      stops: [0, aero ? .53 : .63, 1],
    );
    canvas.drawRRect(
      shape.deflate(1.5),
      paint..shader = gleam.createShader(rect),
    );
    if (!aero) {
      canvas.drawRRect(
        shape.deflate(2.75),
        paint
          ..strokeWidth = 1.5
          ..shader = RadialGradient(
            center: const Alignment(-.82, -1.35),
            radius: .82,
            colors: [light.withValues(alpha: .50), Colors.transparent],
          ).createShader(rect),
      );
    }
  }

  @override
  bool shouldRepaint(_GlassEdge old) =>
      old.material != material || old.radius != radius || old.colors != colors;
}
