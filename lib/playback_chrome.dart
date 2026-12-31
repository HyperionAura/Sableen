import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'player_sheet.dart';

const portraitWideVideoAlignment = Alignment(0, -.14);

class PlaybackMenuAction<T> {
  const PlaybackMenuAction({
    required this.value,
    required this.label,
    required this.icon,
    this.enabled = true,
  });

  final T value;
  final String label;
  final IconData icon;
  final bool enabled;
}

class PlaybackMenu<T> extends StatelessWidget {
  const PlaybackMenu({
    super.key,
    required this.items,
    required this.onSelected,
    required this.onOpened,
    this.rotated = false,
  });

  final List<PlaybackMenuAction<T>> Function(BuildContext) items;
  final ValueChanged<T> onSelected;
  final VoidCallback onOpened;
  final bool rotated;

  @override
  Widget build(BuildContext context) {
    final label = context.tr('更多播放设置', '更多播放設定', 'More playback settings');
    const icon = Icon(Icons.more_horiz_rounded);
    if (rotated) {
      return playerActionButton(
        context,
        tooltip: label,
        icon: icon,
        onPressed: () async {
          onOpened();
          final selected = await showPlayerSheet<T>(
            context: context,
            rotated: true,
            builder: (context) => ListView(
              primary: false,
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                for (final action in items(context))
                  ListTile(
                    leading: Icon(action.icon),
                    title: Text(action.label),
                    enabled: action.enabled,
                    onTap: action.enabled
                        ? () => Navigator.pop(context, action.value)
                        : null,
                  ),
              ],
            ),
          );
          if (context.mounted && selected != null) onSelected(selected);
        },
      );
    }
    return PopupMenuButton<T>(
      tooltip: label,
      iconSize: 20,
      padding: EdgeInsets.zero,
      position: PopupMenuPosition.over,
      constraints: const BoxConstraints(minWidth: 192, maxWidth: 320),
      popUpAnimationStyle: TheaterMotion.panel(context),
      style: glassIconStyle(context),
      icon: icon,
      onOpened: onOpened,
      onSelected: onSelected,
      itemBuilder: (context) => [
        for (final action in items(context))
          PopupMenuItem<T>(
            value: action.value,
            enabled: action.enabled,
            child: Row(
              children: [
                Icon(action.icon, size: 20),
                const SizedBox(width: 12),
                Flexible(child: Text(action.label)),
              ],
            ),
          ),
      ],
    );
  }
}

/// Places the viewing controls over the mounted video surface.
class PlaybackChrome extends StatefulWidget {
  const PlaybackChrome({
    super.key,
    required this.visible,
    required this.back,
    required this.actions,
    required this.title,
    required this.episode,
    required this.settings,
    required this.transport,
    required this.onPickEpisode,
    this.portrait = false,
    this.pictureWidth,
    this.onOpenCatalog,
    this.onNextRecommendation,
    this.quickSetting,
    this.onWatchLandscape,
    this.videoAspectRatio,
  });

  final bool visible;
  final Widget back;
  final List<Widget> actions;
  final String title;
  final String episode;
  final List<Widget> settings;
  final Widget transport;
  final VoidCallback? onPickEpisode;
  final VoidCallback? onOpenCatalog;
  final VoidCallback? onNextRecommendation;
  final bool portrait;
  final double? pictureWidth;
  final Widget? quickSetting;
  final VoidCallback? onWatchLandscape;
  final double? videoAspectRatio;

  @override
  State<PlaybackChrome> createState() => _PlaybackChromeState();
}

class _PlaybackChromeState extends State<PlaybackChrome>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController.unbounded(
    vsync: this,
    value: widget.visible ? 1 : 0,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TheaterMotion.reduced(context)) {
      _progress.value = widget.visible ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(PlaybackChrome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    final target = widget.visible ? 1.0 : 0.0;
    if (TheaterMotion.reduced(context)) {
      _progress.value = target;
    } else {
      TheaterMotion.settle(_progress, target, expressive: widget.visible);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  Widget _move(Widget child, double travel) => AnimatedBuilder(
    animation: _progress,
    child: child,
    builder: (_, child) => Transform.translate(
      offset: Offset(0, (1 - _progress.value) * travel),
      child: Opacity(opacity: _progress.value.clamp(0, 1), child: child),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final portrait = widget.portrait;
    final onPicture = portrait && !highContrast;
    Widget headerAction(String label, IconData icon, VoidCallback onPressed) =>
        TextButton.icon(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            foregroundColor: onPicture ? colors.onMedia : colors.onSurface,
            backgroundColor: onPicture
                ? colors.mediaControl
                : colors.surfaceContainer,
          ),
          icon: Icon(icon, size: 18),
          label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        );
    final openCatalog = widget.onOpenCatalog;
    final roomBelowPicture =
        portrait &&
        widget.videoAspectRatio != null &&
        MediaQuery.sizeOf(context).height >= 700 &&
        MediaQuery.textScalerOf(context).scale(22) <= 26;
    final metadata = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Tooltip(
            message: widget.title,
            excludeFromSemantics: true,
            child: Text(
              widget.title,
              maxLines: roomBelowPicture
                  ? 3
                  : portrait
                  ? 2
                  : 1,
              overflow: TextOverflow.ellipsis,
              style:
                  (portrait
                          ? theme.textTheme.titleLarge
                          : theme.textTheme.titleMedium)
                      ?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                        color: onPicture ? colors.onMedia : colors.onSurface,
                      ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          widget.episode,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: onPicture
                ? colors.onMedia.withValues(alpha: .9)
                : colors.onSurfaceVariant,
          ),
        ),
      ],
    );

    final episodeLabel = context.tr('选集', '選集', 'Episodes');
    Widget picker({bool expanded = false}) => Tooltip(
      message: episodeLabel,
      child: FilledButton.tonal(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 48),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          backgroundColor: onPicture
              ? colors.mediaControl
              : colors.secondaryContainer,
          foregroundColor: onPicture
              ? colors.onMedia
              : colors.onSecondaryContainer,
        ),
        onPressed: widget.onPickEpisode,
        child: Row(
          mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
          children: [
            const Icon(Icons.video_library_outlined, size: 19),
            const SizedBox(width: 10),
            Flexible(child: Text(episodeLabel)),
            if (portrait) ...[
              if (expanded) const Spacer(),
              const SizedBox(width: 6),
              const Icon(Icons.chevron_right_rounded, size: 18),
            ],
          ],
        ),
      ),
    );

    Widget buildControls({
      required bool sideActions,
      required bool inlinePicker,
    }) {
      final footer = SingleChildScrollView(
        primary: false,
        padding: EdgeInsets.fromLTRB(
          portrait ? 4 : 16,
          10,
          portrait ? 4 : 16,
          0,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (inlinePicker)
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(child: metadata),
                  const SizedBox(width: 12),
                  picker(),
                ],
              )
            else ...[
              metadata,
              const SizedBox(height: 8),
              if (portrait) picker(expanded: true),
            ],
            const SizedBox(height: 4),
            if (!sideActions)
              Wrap(
                spacing: portrait ? 8 : 4,
                runSpacing: portrait ? 8 : 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!portrait) ...[picker(), ...widget.settings],
                  ...widget.actions,
                ],
              ),
            widget.transport,
          ],
        ),
      );
      if (portrait && !highContrast) return footer;
      return Material(
        color: colors.surfaceContainer.withValues(
          alpha: highContrast ? 1 : .94,
        ),
        borderRadius: TheaterCorners.panel,
        clipBehavior: Clip.antiAlias,
        child: footer,
      );
    }

    final landscape = widget.onWatchLandscape;

    return AnimatedBuilder(
      animation: _progress,
      builder: (_, child) => !widget.visible && !_progress.isAnimating
          ? const SizedBox.shrink()
          : child!,
      child: IgnorePointer(
        ignoring: !widget.visible,
        child: ExcludeFocus(
          excluding: !widget.visible,
          child: ExcludeSemantics(
            excluding: !widget.visible,
            child: CustomPaint(
              painter: _PlaybackScrim(_progress, colors.scrim),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final aspect = widget.videoAspectRatio;
                  final size = constraints.biggest;
                  final gesture = MediaQuery.systemGestureInsetsOf(context);
                  // Keep the actions close to the picture with a 72 dp gutter
                  // on each side. Short landscape windows need room for the
                  // action row so the timeline stays above the bottom edge.
                  final frame = widget.pictureWidth ?? size.width;
                  final stage = (frame + 144).clamp(600.0, double.infinity);
                  final sideInset = ((size.width - stage) / 2).clamp(
                    12.0,
                    double.infinity,
                  );
                  final minimum = EdgeInsets.fromLTRB(
                    gesture.left.clamp(sideInset, double.infinity),
                    8,
                    gesture.right.clamp(sideInset, double.infinity),
                    gesture.bottom.clamp(12.0, double.infinity),
                  );
                  final padding = MediaQuery.paddingOf(context);
                  final safeSize = EdgeInsets.fromLTRB(
                    padding.left.clamp(minimum.left, double.infinity),
                    padding.top.clamp(minimum.top, double.infinity),
                    padding.right.clamp(minimum.right, double.infinity),
                    padding.bottom.clamp(minimum.bottom, double.infinity),
                  ).deflateSize(size);
                  final sideActions =
                      portrait &&
                      safeSize.height >=
                          400 +
                              MediaQuery.textScalerOf(context).scale(24) * 2 &&
                      safeSize.width >= 260;
                  final pictureBottom = landscape != null && aspect != null
                      ? portraitWideVideoAlignment
                            .inscribe(
                              applyBoxFit(
                                BoxFit.contain,
                                Size(aspect, 1),
                                size,
                              ).destination,
                              Offset.zero & size,
                            )
                            .bottom
                      : null;
                  return SafeArea(
                    minimum: minimum,
                    child: CustomMultiChildLayout(
                      delegate: _PlaybackLayout(
                        portrait: portrait,
                        pictureBottom: pictureBottom == null
                            ? null
                            : pictureBottom -
                                  MediaQuery.paddingOf(context).top
                                      .clamp(8, double.infinity),
                        textDirection: Directionality.of(context),
                      ),
                      children: [
                        LayoutId(
                          id: _PlaybackSlot.controls,
                          child: _move(
                            buildControls(
                              sideActions: sideActions,
                              inlinePicker:
                                  portrait &&
                                  safeSize.width >= 280 &&
                                  MediaQuery.textScalerOf(context).scale(14) <=
                                      19,
                            ),
                            12,
                          ),
                        ),
                        LayoutId(
                          id: _PlaybackSlot.back,
                          child: _move(
                            openCatalog == null
                                ? widget.back
                                : headerAction(
                                    context.tr('剧场', '劇場', 'Theater'),
                                    Icons.arrow_back_rounded,
                                    openCatalog,
                                  ),
                            -8,
                          ),
                        ),
                        if (widget.onNextRecommendation case final onNext?)
                          LayoutId(
                            id: _PlaybackSlot.recommendation,
                            child: _move(
                              headerAction(
                                context.tr('换一部', '換一部', 'Play another series'),
                                Icons.keyboard_double_arrow_up_rounded,
                                onNext,
                              ),
                              -8,
                            ),
                          ),
                        if (widget.quickSetting case final setting?)
                          LayoutId(
                            id: _PlaybackSlot.quick,
                            child: _move(setting, -8),
                          ),
                        if (sideActions && widget.actions.isNotEmpty)
                          LayoutId(
                            id: _PlaybackSlot.actions,
                            child: _move(
                              SingleChildScrollView(
                                primary: false,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: 12,
                                  children: [
                                    for (final action in widget.actions)
                                      SizedBox.square(
                                        dimension: 48,
                                        child: action,
                                      ),
                                  ],
                                ),
                              ),
                              8,
                            ),
                          ),
                        if (pictureBottom != null)
                          LayoutId(
                            id: _PlaybackSlot.landscape,
                            child: _move(
                              FilledButton.tonalIcon(
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size(0, 48),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  shape: const StadiumBorder(),
                                ),
                                onPressed: landscape,
                                icon: const Icon(
                                  Icons.screen_rotation_outlined,
                                  size: 18,
                                ),
                                label: Text(
                                  context.tr(
                                    '横屏观看',
                                    '橫向觀看',
                                    'Watch in landscape',
                                  ),
                                ),
                              ),
                              6,
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _PlaybackSlot { back, recommendation, quick, controls, actions, landscape }

class _PlaybackLayout extends MultiChildLayoutDelegate {
  _PlaybackLayout({
    required this.portrait,
    required this.pictureBottom,
    required this.textDirection,
  });

  final bool portrait;
  final double? pictureBottom;
  final TextDirection textDirection;

  @override
  void performLayout(Size size) {
    final back = layoutChild(_PlaybackSlot.back, BoxConstraints.loose(size));
    const gap = 8.0;
    var top = back.height;
    var quickWidth = 0.0;
    if (hasChild(_PlaybackSlot.quick)) {
      final quick = layoutChild(
        _PlaybackSlot.quick,
        BoxConstraints(
          maxWidth: (size.width - back.width - gap).clamp(0.0, size.width),
          maxHeight: size.height,
        ),
      );
      if (quick.height > top) top = quick.height;
      quickWidth = quick.width;
      positionChild(
        _PlaybackSlot.quick,
        Offset(
          textDirection == TextDirection.ltr ? size.width - quick.width : 0,
          0,
        ),
      );
    }
    if (hasChild(_PlaybackSlot.recommendation)) {
      final room = (size.width - back.width - quickWidth - 2 * gap).clamp(
        0.0,
        size.width,
      );
      final action = layoutChild(
        _PlaybackSlot.recommendation,
        BoxConstraints(maxWidth: room, maxHeight: size.height),
      );
      if (action.height > top) top = action.height;
      final leading = (size.width - action.width) / 2;
      final start = leading.clamp(
        back.width + gap,
        back.width + gap + room - action.width,
      );
      positionChild(
        _PlaybackSlot.recommendation,
        Offset(
          textDirection == TextDirection.ltr
              ? start
              : size.width - start - action.width,
          0,
        ),
      );
    }
    final minTop = (top + gap).clamp(0.0, size.height);
    final controls = layoutChild(
      _PlaybackSlot.controls,
      BoxConstraints.tightFor(
        width: portrait ? size.width : size.width.clamp(0.0, 720),
      ).copyWith(maxHeight: size.height - minTop),
    );
    final controlsTop = size.height - controls.height;
    positionChild(
      _PlaybackSlot.controls,
      Offset((size.width - controls.width) / 2, controlsTop),
    );
    if (hasChild(_PlaybackSlot.actions)) {
      const actionsGap = 14.0;
      final actions = layoutChild(
        _PlaybackSlot.actions,
        BoxConstraints(
          maxWidth: size.width,
          maxHeight: (controlsTop - minTop - actionsGap).clamp(
            0.0,
            size.height,
          ),
        ),
      );
      positionChild(
        _PlaybackSlot.actions,
        Offset(
          textDirection == TextDirection.ltr ? size.width - actions.width : 0,
          controlsTop - actions.height - actionsGap,
        ),
      );
    }
    if (hasChild(_PlaybackSlot.landscape)) {
      final button = layoutChild(
        _PlaybackSlot.landscape,
        BoxConstraints(
          maxWidth: (size.width - 120).clamp(0.0, 300),
          maxHeight: (controlsTop - minTop - gap).clamp(0.0, size.height),
        ),
      );
      if (button.height > 0) {
        final y = (pictureBottom! + gap).clamp(
          minTop,
          controlsTop - button.height - gap,
        );
        positionChild(
          _PlaybackSlot.landscape,
          Offset((size.width - button.width) / 2, y),
        );
      } else {
        positionChild(_PlaybackSlot.landscape, Offset.zero);
      }
    }
    positionChild(
      _PlaybackSlot.back,
      Offset(
        textDirection == TextDirection.ltr ? 0 : size.width - back.width,
        0,
      ),
    );
  }

  @override
  bool shouldRelayout(_PlaybackLayout oldDelegate) =>
      oldDelegate.portrait != portrait ||
      oldDelegate.pictureBottom != pictureBottom ||
      oldDelegate.textDirection != textDirection;
}

class _PlaybackScrim extends CustomPainter {
  _PlaybackScrim(this.progress, this.color) : super(repaint: progress);

  final Animation<double> progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final opacity = progress.value.clamp(0.0, 1.0);
    if (opacity == 0) return;
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            color.withValues(alpha: opacity * .55),
            color.withValues(alpha: 0),
            color.withValues(alpha: 0),
            color.withValues(alpha: opacity * .94),
          ],
          stops: const [0, .26, .58, 1],
        ).createShader(rect),
    );
  }

  @override
  bool? hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_PlaybackScrim oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}
