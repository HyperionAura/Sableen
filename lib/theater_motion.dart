import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

abstract final class TheaterMotion {
  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) == true ||
      WidgetsBinding
          .instance
          .platformDispatcher
          .accessibilityFeatures
          .reduceMotion;

  static Duration duration(
    BuildContext context, [
    Duration normal = Durations.medium2,
  ]) => reduced(context) ? Duration.zero : normal;

  static AnimationStyle panel(BuildContext context) => reduced(context)
      ? AnimationStyle.noAnimation
      : const AnimationStyle(
          duration: Durations.medium4,
          reverseDuration: Durations.short4,
          curve: Easing.emphasizedDecelerate,
          reverseCurve: Easing.emphasizedAccelerate,
        );

  static ChipAnimationStyle chip(BuildContext context) => ChipAnimationStyle(
    selectAnimation: AnimationStyle(
      duration: duration(context, Durations.short4),
      reverseDuration: duration(context, Durations.short3),
    ),
  );

  static RectTween posterPath(Rect? begin, Rect? end) =>
      MaterialRectCenterArcTween(begin: begin, end: end);

  static void settle(
    AnimationController controller,
    double target, {
    double? velocity,
    bool expressive = true,
  }) {
    controller.animateWith(
      SpringSimulation(
        expressive
            ? Springs.expressiveFastSpatial
            : Springs.standardDefaultSpatial,
        controller.value,
        target,
        velocity ?? controller.velocity,
        snapToEnd: true,
      ),
    );
  }
}

/// Slides arriving content while keeping its subtree mounted.
class MotionIn extends StatefulWidget {
  const MotionIn({
    super.key,
    required this.from,
    required this.child,
    this.destination,
  });

  final Offset from;
  final Widget child;
  final int? destination;

  @override
  State<MotionIn> createState() => _MotionInState();
}

class _MotionInState extends State<MotionIn>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController.unbounded(vsync: this);
  late Offset _origin = widget.from;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TheaterMotion.reduced(context)) {
      _progress.value = 1;
    } else if (!_started) {
      TheaterMotion.settle(_progress, 1);
    }
    _started = true;
  }

  @override
  void didUpdateWidget(MotionIn oldWidget) {
    super.didUpdateWidget(oldWidget);
    final destination = widget.destination;
    final previous = oldWidget.destination;
    if (destination == null || previous == null || destination == previous) {
      return;
    }
    _origin = Offset(
      destination > previous ? widget.from.dx : -widget.from.dx,
      widget.from.dy,
    );
    if (TheaterMotion.reduced(context)) {
      _progress.value = 1;
    } else {
      _progress.value = 0;
      TheaterMotion.settle(_progress, 1);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _progress,
    child: widget.child,
    builder: (_, child) => Transform.translate(
      offset: _origin * (1 - _progress.value),
      child: child,
    ),
  );
}
