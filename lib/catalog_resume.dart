import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'episode_media.dart';
import 'library.dart';
import 'playback_labels.dart';
import 'src/rust/api/library.dart';

class CatalogResume extends StatelessWidget {
  const CatalogResume({
    super.key,
    required this.library,
    required this.onOpen,
    required this.insets,
  });

  final Library library;
  final void Function(Drama, Episode) onOpen;
  final EdgeInsets insets;

  ({Drama title, Episode episode, Progress progress})? get _current {
    for (final progress in library.latestByDrama.values) {
      if (progress.completed ||
          progress.positionMs <= 0 ||
          progress.positionMs >= progress.durationMs) {
        continue;
      }
      final title = library.byId[progress.drama];
      if (title == null) continue;
      final index = title.startingIndex(selectedId: progress.episode);
      if (index == null) continue;
      final episode = title.episodes[index];
      final publicFull =
          episode.hasHongguoPublicVideo &&
          episode.isPublishedCut(progress.durationMs);
      if (!publicFull &&
          (episode.replacesShorterCut(progress) ||
              episode.hasLongerHistory(progress))) {
        continue;
      }
      return (title: title, episode: episode, progress: progress);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    if (current == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final fraction = current.progress.positionMs / current.progress.durationMs;
    return Padding(
      padding: insets,
      child: Material(
        color: colors.primaryContainer,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadiusDirectional.only(
            topStart: TheaterCorners.extraLarge,
            topEnd: TheaterCorners.large,
            bottomStart: TheaterCorners.large,
            bottomEnd: TheaterCorners.extraLarge,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => onOpen(current.title, current.episode),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                DecoratedBox(
                  decoration: ShapeDecoration(
                    color: colors.primary,
                    shape: MaterialShapeBorder(
                      shape: MaterialShapes.cookie6Sided,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Icon(
                      Icons.play_arrow_rounded,
                      color: colors.onPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr('继续观看', '繼續觀看', 'Continue watching'),
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      Text(
                        '${current.title.title} · ${episodeDisplayTitle(context, current.episode.title)}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: colors.onPrimaryContainer,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      LinearProgressIndicator(
                        value: fraction,
                        minHeight: 4,
                        color: colors.primary,
                        backgroundColor: colors.onPrimaryContainer.withValues(
                          alpha: .16,
                        ),
                        borderRadius: const BorderRadius.all(
                          TheaterCorners.extraSmall,
                        ),
                        semanticsLabel: playbackClock(
                          current.progress.positionMs,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
