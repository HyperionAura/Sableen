import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const playbackStepMs = 5000;

/// Keep the center target relative to the visible video on wide displays.
/// The vertical drag recognizer belongs to EpisodeSwipe, above these taps.
class PlaybackTapZones extends StatelessWidget {
  const PlaybackTapZones({
    super.key,
    required this.pictureWidth,
    required this.onSeek,
    required this.child,
  });

  final double pictureWidth;
  final ValueChanged<int> onSeek;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    Widget side(int direction) => Expanded(
      child: GestureDetector(
        key: ValueKey(direction < 0 ? 'seek-back' : 'seek-forward'),
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: () => onSeek(direction * playbackStepMs),
      ),
    );
    return Center(
      child: FractionallySizedBox(
        heightFactor: .45,
        child: Row(
          textDirection: TextDirection.ltr,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            side(-1),
            SizedBox(width: pictureWidth * .45, child: child),
            side(1),
          ],
        ),
      ),
    );
  }
}

class PlaybackShortcuts extends StatelessWidget {
  const PlaybackShortcuts({
    super.key,
    required this.onToggle,
    required this.onEpisode,
    required this.onSeek,
    required this.child,
    this.enabled = true,
    this.onFullscreen,
    this.onPicker,
    this.onControls,
  });

  final VoidCallback onToggle;
  final ValueChanged<int> onEpisode;
  final ValueChanged<int> onSeek;
  final Widget child;
  final bool enabled;
  final VoidCallback? onFullscreen;
  final VoidCallback? onPicker;
  final VoidCallback? onControls;

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    includeSemantics: false,
    onKeyEvent: (_, event) {
      final keyboard = HardwareKeyboard.instance;
      if (!enabled ||
          ModalRoute.of(context)?.isCurrent == false ||
          keyboard.isAltPressed ||
          keyboard.isControlPressed ||
          keyboard.isMetaPressed ||
          keyboard.isShiftPressed ||
          event is! KeyDownEvent && event is! KeyRepeatEvent) {
        return KeyEventResult.ignored;
      }
      switch (event.logicalKey) {
        case LogicalKeyboardKey.space:
        case LogicalKeyboardKey.keyK:
          if (event is KeyDownEvent) onToggle();
        case LogicalKeyboardKey.arrowUp:
        case LogicalKeyboardKey.pageUp:
          if (event is KeyDownEvent) onEpisode(-1);
        case LogicalKeyboardKey.arrowDown:
        case LogicalKeyboardKey.pageDown:
          if (event is KeyDownEvent) onEpisode(1);
        case LogicalKeyboardKey.keyF:
          if (onFullscreen == null) return KeyEventResult.ignored;
          if (event is KeyDownEvent) onFullscreen!();
        case LogicalKeyboardKey.keyJ:
          if (onPicker == null) return KeyEventResult.ignored;
          if (event is KeyDownEvent) onPicker!();
        case LogicalKeyboardKey.keyC:
          if (onControls == null) return KeyEventResult.ignored;
          if (event is KeyDownEvent) onControls!();
        case LogicalKeyboardKey.arrowLeft:
          onSeek(-playbackStepMs);
        case LogicalKeyboardKey.arrowRight:
          onSeek(playbackStepMs);
        default:
          return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    },
    child: child,
  );
}
