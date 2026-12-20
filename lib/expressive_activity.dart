import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'theater_motion.dart';

class ExpressiveActivity extends StatefulWidget {
  const ExpressiveActivity({super.key, required this.label, this.size = 28});

  final String label;
  final double size;

  @override
  State<ExpressiveActivity> createState() => _ExpressiveActivityState();
}

class _ExpressiveActivityState extends State<ExpressiveActivity>
    with SingleTickerProviderStateMixin {
  late final _cycle = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TheaterMotion.reduced(context)) {
      _cycle.stop();
      _cycle.value = 0;
    } else if (!_cycle.isAnimating) {
      _cycle.repeat();
    }
  }

  @override
  void dispose() {
    _cycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    label: widget.label,
    child: RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _ActivityShape(_cycle, Theme.of(context).colorScheme.primary),
      ),
    ),
  );
}

class _ActivityShape extends CustomPainter {
  _ActivityShape(this.phase, this.color) : super(repaint: phase);

  final Animation<double> phase;
  final Color color;
  static final _shapes = [
    MaterialShapeBorder(shape: MaterialShapes.cookie9Sided),
    MaterialShapeBorder(shape: MaterialShapes.clover4Leaf),
    MaterialShapeBorder(shape: MaterialShapes.softBurst),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final step = phase.value * _shapes.length;
    final from = step.floor() % _shapes.length;
    final to = (from + 1) % _shapes.length;
    final t = Easing.standard.transform(step % 1);
    final shape = ShapeBorder.lerp(_shapes[from], _shapes[to], t)!;
    final bounds = (Offset.zero & size).deflate(size.shortestSide * .06);
    canvas.save();
    canvas.translate(bounds.center.dx, bounds.center.dy);
    canvas.rotate(phase.value * 2 * math.pi);
    canvas.translate(-bounds.center.dx, -bounds.center.dy);
    canvas.drawPath(shape.getOuterPath(bounds), Paint()..color = color);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ActivityShape oldDelegate) =>
      oldDelegate.phase != phase || oldDelegate.color != color;
}
