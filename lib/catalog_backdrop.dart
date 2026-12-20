import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'design.dart';

class CatalogBackdrop extends StatefulWidget {
  const CatalogBackdrop({super.key, required this.palette});

  final Palette palette;

  @override
  State<CatalogBackdrop> createState() => _CatalogBackdropState();
}

class _CatalogBackdropState extends State<CatalogBackdrop>
    with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 30),
    animationBehavior: AnimationBehavior.preserve,
  );
  late final AppLifecycleListener _lifecycle;
  bool _visible = false;
  bool _highContrast = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _syncAnimation);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _highContrast = MediaQuery.highContrastOf(context);
    final reduced = TheaterMotion.reduced(context);
    final currentRoute = ModalRoute.isCurrentOf(context) ?? true;
    final ticking = TickerMode.valuesOf(context).enabled;
    _visible = !_highContrast && !reduced && currentRoute && ticking;
    _syncAnimation(WidgetsBinding.instance.lifecycleState);
  }

  void _syncAnimation(AppLifecycleState? state) {
    if (_visible && (state == null || state == AppLifecycleState.resumed)) {
      if (!_phase.isAnimating) _phase.repeat();
    } else {
      _phase.stop();
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (_highContrast) return ColoredBox(color: colors.surface);

    final amoled = widget.palette == Palette.amoled;
    final dark = colors.brightness == Brightness.dark;
    final wash = Color.alphaBlend(
      colors.primaryContainer.withValues(alpha: dark ? .28 : .37),
      colors.surfaceContainerHigh,
    );
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surface,
          gradient: amoled
              ? null
              : LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [wash, colors.surfaceContainerLow, colors.surface],
                  stops: const [0, .36, .72],
                ),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final scale = constraints.maxWidth.clamp(280.0, 880.0);
            return Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: double.infinity,
                height: scale * .68,
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _BackdropShapes(
                      phase: _phase,
                      scale: scale,
                      primary: colors.primary.withValues(
                        alpha: dark ? .085 : .065,
                      ),
                      accent: colors.tertiary.withValues(
                        alpha: dark ? .10 : .08,
                      ),
                    ),
                    willChange: _visible,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _BackdropShapes extends CustomPainter {
  _BackdropShapes({
    required this.phase,
    required this.scale,
    required this.primary,
    required this.accent,
  }) : super(repaint: phase);

  final Animation<double> phase;
  final double scale;
  final Color primary;
  final Color accent;

  static const _unitBounds = Rect.fromLTWH(-.5, -.5, 1, 1);
  static final _clam = MaterialShapeBorder(shape: MaterialShapes.clamShell)
      .getOuterPath(_unitBounds);
  static final _cookie = MaterialShapeBorder(shape: MaterialShapes.cookie9Sided)
      .getOuterPath(_unitBounds);

  @override
  void paint(Canvas canvas, Size size) {
    final angle = phase.value * 2 * math.pi;
    final horizontal = math.sin(angle);
    final vertical = math.cos(angle);

    canvas.clipRect(Offset.zero & size);
    canvas.save();
    canvas.translate(
      scale * (.12 + .055 * horizontal),
      scale * (.02 + .045 * vertical),
    );
    canvas.rotate(-.2 + .14 * horizontal);
    canvas.scale(scale * .92);
    canvas.drawPath(_clam, Paint()..color = primary);
    canvas.restore();

    canvas.save();
    canvas.translate(
      size.width - scale * (.08 + .04 * vertical),
      scale * (.17 + .05 * horizontal),
    );
    canvas.rotate(.22 + .20 * vertical);
    canvas.scale(scale * .68);
    canvas.drawPath(_cookie, Paint()..color = accent);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BackdropShapes old) =>
      phase != old.phase ||
      scale != old.scale ||
      primary != old.primary ||
      accent != old.accent;
}
