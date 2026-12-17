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
  const MotionIn({super.key, required this.from, required this.child});

  final Offset from;
  final Widget child;

  @override
  State<MotionIn> createState() => _MotionInState();
}

class _MotionInState extends State<MotionIn>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController.unbounded(vsync: this);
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
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _progress,
    child: widget.child,
    builder: (_, child) => Transform.translate(
      offset: widget.from * (1 - _progress.value),
      child: child,
    ),
  );
}
