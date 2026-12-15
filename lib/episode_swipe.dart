import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';

import 'theater_motion.dart';

/// Adds directional feedback to one mounted video surface.
class EpisodeSwipe extends StatefulWidget {
  const EpisodeSwipe({
    super.key,
    required this.picture,
    required this.onStep,
    required this.canStep,
    required this.enabled,
    this.overlay,
  });

  final Widget picture;
  final Widget? overlay;
  final bool Function(int offset) onStep;
  final bool Function(int offset) canStep;
  final bool enabled;

  @override
  State<EpisodeSwipe> createState() => _EpisodeSwipeState();
}

class _EpisodeSwipeState extends State<EpisodeSwipe>
    with SingleTickerProviderStateMixin {
  late final _offset = AnimationController.unbounded(vsync: this);
  double _distance = 0;
  double _startOffset = 0;
  double _height = 0;
  bool _forward = false;
  bool _backward = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TheaterMotion.reduced(context)) _offset.value = 0;
  }

  @override
  void didUpdateWidget(EpisodeSwipe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && oldWidget.enabled && _distance != 0) {
      _settle(committed: false);
    }
  }

  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  void _settle({required bool committed, double velocity = 0}) {
    _distance = 0;
    if (_offset.value == 0) return;
    if (TheaterMotion.reduced(context)) {
      _offset.value = 0;
    } else {
      TheaterMotion.settle(
        _offset,
        0,
        velocity: velocity.clamp(-1000.0, 1000.0),
        expressive: committed,
      );
    }
  }

  void _drag(DragUpdateDetails details) {
    _distance += details.primaryDelta ?? 0;
    if (TheaterMotion.reduced(context)) return;
    final limit = math.min(_height * .16, 104.0);
    final available = _distance < 0 ? _forward : _backward;
    final fraction = available ? .42 : .14;
    _offset.value = (_startOffset + _distance * fraction).clamp(-limit, limit);
  }

  void _release(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final threshold = (_height * .13).clamp(44.0, 92.0);
    final direction = _distance.abs() >= threshold
        ? _distance
        : _distance.abs() >= 18 &&
              velocity.abs() >= 560 &&
              _distance.sign == velocity.sign
        ? velocity
        : 0;
    final committed =
        widget.enabled &&
        direction != 0 &&
        widget.onStep(direction < 0 ? 1 : -1);
    _settle(committed: committed, velocity: velocity * (committed ? .32 : .14));
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    dragStartBehavior: DragStartBehavior.down,
    excludeFromSemantics: true,
    onVerticalDragStart: widget.enabled
        ? (_) {
            _height = context.size?.height ?? 0;
            _distance = 0;
            _offset.stop();
            _startOffset = _offset.value;
            _forward = widget.canStep(1);
            _backward = widget.canStep(-1);
          }
        : null,
    onVerticalDragUpdate: widget.enabled ? _drag : null,
    onVerticalDragEnd: widget.enabled ? _release : null,
    onVerticalDragCancel: widget.enabled
        ? () => _settle(committed: false)
        : null,
    child: Stack(
      fit: StackFit.expand,
      children: [
        AnimatedBuilder(
          animation: _offset,
          child: widget.picture,
          builder: (_, child) => Transform.translate(
            offset: Offset(0, _offset.value),
            child: child,
          ),
        ),
        ?widget.overlay,
      ],
    ),
  );
}
