import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'design.dart';

class PlaybackBadge extends StatelessWidget {
  const PlaybackBadge({
    super.key,
    required this.leading,
    required this.label,
    this.tonal = false,
  });

  final Widget leading;
  final String label;
  final bool tonal;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final foreground = tonal
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onMedia;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: tonal
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.scrim.withValues(alpha: .87),
          shape: const StadiumBorder(),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 18, 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconTheme(
                data: IconThemeData(color: foreground, size: 20),
                child: leading,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: foreground,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keeps the current texture mounted and lets short gaps pass without a flash.
class PlaybackWait extends StatefulWidget {
  const PlaybackWait({
    super.key,
    required this.label,
    this.poster,
    this.showPosterImmediately = false,
  });

  final String? label;
  final ImageProvider? poster;
  final bool showPosterImmediately;

  @override
  State<PlaybackWait> createState() => _PlaybackWaitState();
}

class _PlaybackWaitState extends State<PlaybackWait> {
  Timer? _delay;
  bool _showStatus = false;
  ImageProvider? _cover;

  @override
  void initState() {
    super.initState();
    if (widget.label != null) _start();
  }

  void _start() {
    _cover = widget.showPosterImmediately ? widget.poster : null;
    _delay = Timer(Durations.short4, () {
      setState(() {
        _showStatus = true;
        _cover = widget.poster;
      });
    });
  }

  @override
  void didUpdateWidget(PlaybackWait oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.label == null) {
      _delay?.cancel();
      _showStatus = false;
      if (TheaterMotion.reduced(context)) _cover = null;
    } else if (oldWidget.label == null) {
      _start();
    } else if (_showStatus || widget.showPosterImmediately) {
      _cover = widget.poster;
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.label;
    final reduced = TheaterMotion.reduced(context);
    if (_cover == null && !_showStatus) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_cover case final image?)
            AnimatedOpacity(
              opacity: label == null ? 0 : 1,
              duration: TheaterMotion.duration(context, Durations.short3),
              curve: Easing.standardAccelerate,
              onEnd: () {
                if (widget.label == null) setState(() => _cover = null);
              },
              child: ColoredBox(
                color: colors.scrim,
                child: Image(
                  image: image,
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          if (_showStatus && label != null)
            Center(
              child: Semantics(
                label: label,
                liveRegion: true,
                excludeSemantics: true,
                child: PlaybackBadge(
                  label: label,
                  leading: reduced
                      ? const Icon(Icons.hourglass_top_rounded)
                      : SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            color: colors.onMedia,
                            strokeWidth: 2,
                          ),
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
