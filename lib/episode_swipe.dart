import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';

import 'playback_feedback.dart';
import 'theater_motion.dart';

typedef SwipePreview = ({String series, String episode, String label});

/// Adds directional feedback to one mounted video surface.
class EpisodeSwipe extends StatefulWidget {
  const EpisodeSwipe({
    super.key,
    required this.picture,
    required this.onStep,
    required this.preview,
    required this.enabled,
    this.overlay,
  });

  final Widget picture;
  final Widget? overlay;
  final bool Function(int offset) onStep;
  final SwipePreview? Function(int offset) preview;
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
  SwipePreview? _forward;
  SwipePreview? _backward;
  Widget? _hint;
  int _direction = 0;

  double get _threshold => (_height * .13).clamp(44.0, 92.0);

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
    if (committed) _hint = null;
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
    final direction = _distance < 0 ? 1 : -1;
    final preview = direction > 0 ? _forward : _backward;
    if (_direction != direction) {
      _direction = direction;
      _hint = preview == null
          ? null
          : PlaybackBadge(
              label: preview.label,
              tonal: true,
              leading: Icon(
                direction > 0
                    ? Icons.arrow_upward_rounded
                    : Icons.arrow_downward_rounded,
              ),
            );
    }
    final fraction = preview != null ? .42 : .14;
    _offset.value = (_startOffset + _distance * fraction).clamp(-limit, limit);
  }

  void _release(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final direction = _distance.abs() >= _threshold
        ? _distance
        : _distance.abs() >= 18 &&
              velocity.abs() >= 560 &&
              _distance.sign == velocity.sign
        ? velocity
        : 0;
    final step = direction < 0 ? 1 : -1;
    final committed =
        widget.enabled &&
        direction != 0 &&
        // The intro can end under a held finger. Never commit a different
        // destination than the one shown during the drag.
        widget.preview(step) == (step > 0 ? _forward : _backward) &&
        widget.onStep(step);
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
            _direction = 0;
            _hint = null;
            _forward = widget.preview(1);
            _backward = widget.preview(-1);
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
        AnimatedBuilder(
          animation: _offset,
          builder: (_, _) {
            final travel = -_direction * _offset.value;
            if (_hint == null || travel <= 10) return const SizedBox.shrink();
            final progress = ((travel - 10) / (_threshold * .42 - 10)).clamp(
              0.0,
              1.0,
            );
            return IgnorePointer(
              child: ExcludeSemantics(
                child: Align(
                  // Keep the destination clear of a loading badge travelling
                  // with the picture in the opposite direction.
                  alignment: Alignment(0, _direction * .25),
                  child: Transform.translate(
                    offset: Offset(0, _direction * 10 * (1 - progress)),
                    child: Opacity(opacity: progress, child: _hint),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    ),
  );
}
