import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'design.dart';

class TheaterNavigation extends StatefulWidget {
  const TheaterNavigation({
    super.key,
    required this.mode,
    required this.index,
    required this.select,
  });

  final Glass mode;
  final int index;
  final ValueChanged<int> select;

  static double _height(BuildContext context) =>
      54 + MediaQuery.textScalerOf(context).scale(12);

  static double contentInset(BuildContext context) => _height(context) + 22;

  @override
  State<TheaterNavigation> createState() => _TheaterNavigationState();
}

class _TheaterNavigationState extends State<TheaterNavigation>
    with SingleTickerProviderStateMixin {
  late final _selection = AnimationController.unbounded(
    vsync: this,
    value: widget.index.toDouble(),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TheaterMotion.reduced(context)) {
      _selection.value = widget.index.toDouble();
    }
  }

  @override
  void didUpdateWidget(TheaterNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    final target = widget.index.toDouble();
    if (TheaterMotion.reduced(context)) {
      _selection.value = target;
    } else {
      TheaterMotion.settle(_selection, target);
    }
  }

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final mode = widget.mode;
    final opaque = mode == Glass.solid || MediaQuery.highContrastOf(context);
    final dark = colors.brightness == Brightness.dark;
    final aero = mode == Glass.aero;
    final liquid = mode == Glass.liquid;
    final tint = Color.alphaBlend(
      colors.primary.withValues(alpha: aero ? .14 : .025),
      colors.surface,
    );
    final fill = opaque
        ? colors.surfaceContainerHigh
        : tint.withValues(alpha: liquid ? (dark ? .70 : .65) : .72);
    final theme = NavigationBarThemeData(
      indicatorColor: Colors.transparent,
      indicatorShape: MaterialShapeBorder(
        shape: MaterialShapes.pill,
        squash: 1,
      ),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return Theme.of(context).textTheme.labelMedium?.copyWith(
          color: selected ? colors.onPrimaryContainer : colors.onSurface,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 22,
          color: states.contains(WidgetState.selected)
              ? colors.onPrimaryContainer
              : colors.onSurface,
        ),
      ),
    );
    final controls = DecoratedBox(
      decoration: BoxDecoration(
        color: (aero || liquid) && !opaque ? null : fill,
        gradient: (aero || liquid) && !opaque
            ? LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  if (aero)
                    Color.alphaBlend(
                      colors.onMedia.withValues(alpha: dark ? .18 : .35),
                      tint,
                    ).withValues(alpha: .8)
                  else
                    fill,
                  fill,
                  tint.withValues(alpha: dark ? .82 : .74),
                ],
                stops: const [0, .48, .73],
              )
            : null,
      ),
      child: CustomPaint(
        painter: _DestinationHighlight(
          _selection,
          colors.primaryContainer,
          Directionality.of(context),
        ),
        child: RepaintBoundary(
          child: NavigationBarTheme(
            data: theme,
            child: NavigationBar(
              selectedIndex: widget.index,
              onDestinationSelected: (next) {
                selectionFeedback();
                widget.select(next);
              },
              height: TheaterNavigation._height(context),
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              shadowColor: Colors.transparent,
              elevation: 0,
              animationDuration: TheaterMotion.duration(context),
              destinations: [
                for (final (title, icon, active) in [
                  (
                    context.zh('剧场', '劇場'),
                    Icons.movie_outlined,
                    Icons.movie_rounded,
                  ),
                  (
                    context.zh('历史纪录', '歷史紀錄'),
                    Icons.history_outlined,
                    Icons.history_rounded,
                  ),
                  (
                    context.zh('收藏', '收藏'),
                    Icons.bookmarks_outlined,
                    Icons.bookmarks_rounded,
                  ),
                  (
                    context.zh('设置', '設定'),
                    Icons.settings_outlined,
                    Icons.settings_rounded,
                  ),
                ])
                  NavigationDestination(
                    label: title,
                    icon: Icon(icon),
                    selectedIcon: Icon(active),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    final blur = ImageFilterConfig.blur(
      sigmaX: liquid ? 10 : 12,
      sigmaY: liquid ? 10 : 12,
      bounded: true,
    );
    const saturation = ui.ColorFilter.matrix(<double>[
      1.16,
      -.14,
      -.02,
      0,
      0,
      -.04,
      1.06,
      -.02,
      0,
      0,
      -.04,
      -.14,
      1.18,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
    ]);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: CustomPaint(
          foregroundPainter: _GlassRim(
            opaque
                ? colors.outlineVariant
                : colors.onMedia.withValues(alpha: dark ? .56 : .9),
            opaque
                ? colors.outlineVariant
                : colors.shadow.withValues(alpha: dark ? .3 : .18),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: opaque
                ? controls
                : BackdropFilter(
                    filterConfig: liquid
                        ? ImageFilterConfig.compose(
                            inner: blur,
                            outer: const ImageFilterConfig(saturation),
                          )
                        : blur,
                    child: controls,
                  ),
          ),
        ),
      ),
    );
  }
}

class _DestinationHighlight extends CustomPainter {
  _DestinationHighlight(this.selection, this.color, this.direction)
    : super(repaint: selection);

  final Animation<double> selection;
  final Color color;
  final TextDirection direction;
  static final _shape = MaterialShapeBorder(
    shape: MaterialShapes.pill,
    squash: 1,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final index = selection.value.clamp(0.0, 3.0);
    final slot = size.width / 4;
    final x =
        ((direction == TextDirection.rtl ? 3 - index : index) + .5) * slot;
    final pill = Rect.fromCenter(
      center: Offset(x, size.height / 2),
      width: (slot - 8).clamp(0.0, 94.0),
      height: size.height - 12,
    );
    canvas.drawPath(_shape.getOuterPath(pill), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_DestinationHighlight oldDelegate) =>
      oldDelegate.selection != selection ||
      oldDelegate.color != color ||
      oldDelegate.direction != direction;
}

class _GlassRim extends CustomPainter {
  const _GlassRim(this.light, this.shade);
  final Color light;
  final Color shade;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(.6);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [light, shade, light],
        stops: const [0, .58, 1],
      ).createShader(rect);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(rect.shortestSide / 2)),
      paint,
    );
  }

  @override
  bool shouldRepaint(_GlassRim old) => old.light != light || old.shade != shade;
}
