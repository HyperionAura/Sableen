import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'playback_window.dart';

Future<T?> showPlayerSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required bool rotated,
  bool sidePanel = false,
  bool fitContent = false,
  bool keyboardAware = false,
  double maxHeightRatio = 9 / 16,
}) {
  final media = MediaQuery.of(Navigator.of(context).context);
  final pane = playbackPane(media);
  final safeSize = media
      .removeDisplayFeatures(pane)
      .padding
      .deflateSize(pane.size);
  final wide =
      sidePanel &&
      !rotated &&
      safeSize.width >= 840 &&
      safeSize.width > safeSize.height &&
      safeSize.height >= 480;
  if (!rotated && !wide) {
    final ratio = sidePanel ? .86 : maxHeightRatio;
    return showModalBottomSheet<T>(
      context: context,
      anchorPoint: pane.center,
      sheetAnimationStyle: TheaterMotion.panel(context),
      useSafeArea: true,
      isScrollControlled: keyboardAware,
      scrollControlDisabledMaxHeightRatio: ratio,
      showDragHandle: true,
      builder: (context) {
        final content = SafeArea(top: false, child: builder(context));
        if (!keyboardAware) return content;
        return AnimatedPadding(
          duration: TheaterMotion.duration(context, Durations.short2),
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: LayoutBuilder(
            builder: (_, constraints) => ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * ratio,
              ),
              child: content,
            ),
          ),
        );
      },
    );
  }
  if (wide) {
    return showPlayerDialog<T>(
      context: context,
      builder: (context) => LayoutBuilder(
        builder: (context, constraints) => Dialog(
          alignment: AlignmentDirectional.centerEnd,
          insetPadding: const EdgeInsets.all(16),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: 440,
              maxWidth: 440,
              minHeight: fitContent ? 0 : constraints.maxHeight * .85,
              maxHeight: constraints.maxHeight * .85,
            ),
            child: Builder(builder: builder),
          ),
        ),
      ),
    );
  }
  return showPlayerDialog<T>(
    context: context,
    rotated: true,
    builder: (context) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Builder(builder: builder),
      ),
    ),
  );
}

/// Dialog routes are hosted outside the locally rotated video viewport.
Future<T?> showPlayerDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool rotated = false,
}) {
  final media = MediaQuery.of(Navigator.of(context).context);
  return showDialog<T>(
    context: context,
    useRootNavigator: false,
    anchorPoint: playbackPane(media).center,
    animationStyle: TheaterMotion.panel(context),
    builder: (context) => LayoutBuilder(
      builder: (context, constraints) {
        final local = MediaQuery.of(context)
            .copyWith(size: constraints.biggest);
        final rotate = rotated && local.orientation == Orientation.portrait;
        return RotatedBox(
          quarterTurns: rotate ? 1 : 0,
          child: MediaQuery(
            data: rotate ? clockwisePlaybackViewport(local) : local,
            child: Builder(builder: builder),
          ),
        );
      },
    ),
  );
}
