import 'dart:math' as math;
import 'dart:ui' show SemanticsRole;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'drama_details.dart';
import 'episode_media.dart';
import 'favorite_button.dart';
import 'library.dart';
import 'playback_labels.dart';
import 'src/rust/api/library.dart';

class DramaShelf extends StatelessWidget {
  const DramaShelf({
    super.key,
    required this.library,
    required this.titles,
    required this.columns,
    required this.onOpen,
    required this.emptyText,
    this.history = false,
    this.loadingSeries,
  });

  final Library library;
  final List<Drama> titles;
  final int columns;
  final void Function(Drama, ImageProvider, Episode?) onOpen;
  final String emptyText;
  final bool history;
  final String? loadingSeries;

  @override
  Widget build(BuildContext context) {
    if (titles.isEmpty) {
      final theme = Theme.of(context);
      return SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 56),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DecoratedBox(
                decoration: ShapeDecoration(
                  color: theme.colorScheme.secondaryContainer,
                  shape: MaterialShapeBorder(
                    shape: history
                        ? MaterialShapes.cookie6Sided
                        : MaterialShapes.sunny,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Icon(
                    history
                        ? Icons.history_rounded
                        : Icons.movie_filter_outlined,
                    size: 30,
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Semantics(
                container: true,
                role: SemanticsRole.status,
                label: emptyText,
                excludeSemantics: true,
                child: Text(
                  emptyText,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ],
          ),
        ),
      );
    }
    final indices = {
      for (final (index, title) in titles.indexed) title.id: index,
    };
    final latest = library.latestByDrama;
    final theme = Theme.of(context);
    final textScale = MediaQuery.textScalerOf(context);
    final density = MediaQuery.devicePixelRatioOf(context);
    final reduceMotion = TheaterMotion.reduced(context);
    // Scrolling changes the sliver constraints every frame. Keep the child
    // delegate until the available width or the shelf's inputs change.
    double? gridWidth;
    late Widget grid;
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        if (gridWidth == constraints.crossAxisExtent) return grid;
        gridWidth = constraints.crossAxisExtent;
        const gap = 12.0;
        final width =
            (constraints.crossAxisExtent - gap * (columns - 1)) / columns;
        final horizontal = columns == 1 || width >= 340;
        final narrow = !horizontal && width < 150;
        final colors = theme.colorScheme;
        final cardShape = RoundedRectangleBorder(
          borderRadius: const BorderRadiusDirectional.only(
            topStart: TheaterCorners.extraLarge,
            topEnd: TheaterCorners.largeIncreased,
            bottomStart: TheaterCorners.largeIncreased,
            bottomEnd: TheaterCorners.extraLarge,
          ),
          side: BorderSide(color: colors.outlineVariant.withValues(alpha: .48)),
        );
        final posterScrim = BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [colors.scrim.withValues(alpha: 0), colors.mediaControl],
          ),
        );
        final titleStyle =
            (horizontal && width >= 340
                    ? theme.textTheme.titleLarge!
                    : theme.textTheme.titleMedium!)
                .copyWith(
                  fontSize: narrow ? 15 : null,
                  height: 1.24,
                  fontWeight: FontWeight.w700,
                );
        final categoryStyle = theme.textTheme.labelSmall!.copyWith(
          color: colors.primary,
          fontWeight: FontWeight.w700,
        );
        final statusStyle = theme.textTheme.bodySmall!.copyWith(
          fontSize: narrow ? 11.5 : null,
        );
        final statusLines =
            !horizontal && width - 24 >= textScale.scale(12) * 11 ? 1 : 2;
        double lineHeight(TextStyle style) =>
            textScale.scale(style.fontSize!) * (style.height ?? 1.4);
        final textHeight =
            lineHeight(titleStyle) * 2 + lineHeight(statusStyle) * statusLines;
        final extent = horizontal
            ? math.max(
                width >= 340 ? (width * .42).clamp(148.0, 218.0) : 140.0,
                32 + textHeight + lineHeight(categoryStyle),
              )
            : width * 1.34 + textHeight + 24;
        final posterWidth = horizontal
            ? math.min(width * .38, extent * .76)
            : width;
        final pixels = (posterWidth * math.min(2.5, density) / 32).ceil() * 32;
        return grid = SliverGrid.builder(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: gap,
            mainAxisSpacing: 16,
            mainAxisExtent: extent,
          ),
          itemCount: titles.length,
          findChildIndexCallback: (key) =>
              key is ValueKey<String> ? indices[key.value] : null,
          itemBuilder: (context, index) {
            final listed = titles[index];
            final drama = history ? listed : library.guestEdition(listed);
            final origin = library.publishers[drama.id];
            final progress = latest[drama.id];
            final start = progress == null
                ? null
                : drama.startingIndex(
                    last: progress,
                    selectedId: progress.episode,
                  );
            final ep = start == null ? null : drama.episodes[start];
            final fraction =
                progress != null &&
                    ep != null &&
                    ep.id == progress.episode &&
                    !ep.replacesShorterCut(progress) &&
                    progress.durationMs > 0
                ? (progress.positionMs / progress.durationMs).clamp(0.0, 1.0)
                : null;
            final loading = loadingSeries == drama.id;
            final coverage = loading
                ? context.tr('正在加载分集…', '正在載入分集…', 'Loading episodes…')
                : episodeCoverageLabel(
                    context,
                    drama,
                    canLoadEpisodes: library.canLoadEpisodes(drama),
                    compact: narrow,
                  );
            final category = library.catalogId(drama.id) != drama.id
                ? 'FlickReels'
                : origin == Publisher.comic
                ? context.tr('红果漫剧', '紅果漫劇', 'Hongguo Comics')
                : context.tr('红果短剧', '紅果短劇', 'Hongguo Dramas');
            final episodeTitle = ep == null
                ? null
                : episodeDisplayTitle(context, ep.title);
            final resumeLabel = history && fraction != null
                ? '$episodeTitle · ${progress!.completed ? context.tr('已看完', '已看完', 'Watched') : playbackClock(progress.positionMs)}'
                : null;
            final asset = library.posters[drama.id];
            final ImageProvider original = asset != null
                ? AssetImage(asset)
                : drama.cover == null
                ? const AssetImage('assets/brand/sableen.png')
                : NetworkImage(
                    drama.cover!,
                    webHtmlElementStrategy: WebHtmlElementStrategy.fallback,
                  );
            final resize = asset != null || (!kIsWeb && drama.cover != null);
            final ImageProvider image = resize
                ? ResizeImage(
                    original,
                    width: pixels.clamp(32, 560),
                    height: (pixels * 3 ~/ 2).clamp(48, 840),
                    policy: ResizeImagePolicy.fit,
                  )
                : original;
            final remote = asset == null && drama.cover != null;
            final cover = Image(
              image: image,
              fit: BoxFit.cover,
              excludeFromSemantics: true,
              frameBuilder: remote
                  ? (_, child, frame, _) =>
                        frame == null ? const _PosterPlaceholder() : child
                  : null,
              errorBuilder: (_, _, _) => const _PosterPlaceholder(),
            );
            final art = reduceMotion
                ? cover
                : Hero(
                    tag: drama.id,
                    createRectTween: TheaterMotion.posterPath,
                    child: cover,
                  );
            final poster = Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: colors.surfaceContainerHigh, child: art),
                if (!horizontal)
                  PositionedDirectional(
                    start: 0,
                    end: 0,
                    bottom: 0,
                    child: DecoratedBox(
                      decoration: posterScrim,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 28, 10, 9),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.mediaControl,
                              borderRadius: const BorderRadius.all(
                                Radius.circular(16),
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 4,
                              ),
                              child: Text(
                                resumeLabel ?? category,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: colors.onMedia,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (fraction != null &&
                    (history || fraction > 0 && fraction < 1))
                  PositionedDirectional(
                    start: 0,
                    end: 0,
                    bottom: 0,
                    // Keep the card's button role. History already announces
                    // the episode and time through the visible resume label.
                    child: Semantics(
                      excludeSemantics: true,
                      label: history
                          ? null
                          : '$episodeTitle · ${context.tr('已观看', '已觀看', 'Watched')} ${(fraction * 100).floor()}%',
                      child: LinearProgressIndicator(
                        value: fraction,
                        minHeight: 3,
                        stopIndicatorRadius: 0,
                        color: theme.brightness == Brightness.dark
                            ? colors.primary
                            : colors.primaryContainer,
                        backgroundColor: colors.mediaControl,
                      ),
                    ),
                  ),
              ],
            );
            final details = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: horizontal
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                if (horizontal)
                  Text(
                    resumeLabel ??
                        (drama.tags.isNotEmpty
                            ? '$category · ${drama.tags.first}'
                            : category),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: categoryStyle,
                  ),
                if (horizontal) const SizedBox(height: 6),
                Text(
                  drama.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: titleStyle,
                ),
                const SizedBox(height: 4),
                Semantics(
                  liveRegion: loading,
                  child: Text(
                    coverage,
                    maxLines: statusLines,
                    overflow: TextOverflow.ellipsis,
                    style: statusStyle.copyWith(
                      color: loading ? colors.primary : colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            );
            final content = horizontal
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: posterWidth, child: poster),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: details,
                        ),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(height: width * 1.34, child: poster),
                      Expanded(
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Padding(
                            padding: narrow
                                ? const EdgeInsets.fromLTRB(10, 10, 10, 6)
                                : const EdgeInsets.fromLTRB(12, 10, 12, 6),
                            child: details,
                          ),
                        ),
                      ),
                    ],
                  );
            void open() => onOpen(
              drama,
              image,
              !history ||
                      progress == null ||
                      progress.completed &&
                          (ep?.isPreview != true || ep?.playsHongguoApp == true)
                  ? null
                  : ep,
            );
            Future<void> openDetails() async {
              final play = await showDramaDetails(
                context: context,
                library: library,
                drama: drama,
                poster: image,
                category: category,
                canPlay: !loading,
              );
              if (context.mounted && play == true) open();
            }

            return Card.filled(
              key: ValueKey(listed.id),
              margin: EdgeInsets.zero,
              color: colors.surfaceContainerLow,
              shape: cardShape,
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  content,
                  Material(
                    type: MaterialType.transparency,
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(
                          LogicalKeyboardKey.enter,
                          shift: true,
                        ): openDetails,
                        const SingleActivator(LogicalKeyboardKey.contextMenu):
                            openDetails,
                      },
                      child: Semantics(
                        button: true,
                        child: InkWell(
                          onTap: loading ? null : open,
                          onLongPress: openDetails,
                          onSecondaryTap: openDetails,
                        ),
                      ),
                    ),
                  ),
                  PositionedDirectional(
                    start: 0,
                    top: 2,
                    width: posterWidth,
                    child: Align(
                      alignment: AlignmentDirectional.topEnd,
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(end: 2),
                        child: FavoriteButton(library: library, id: drama.id),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _PosterPlaceholder extends StatelessWidget {
  const _PosterPlaceholder();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [colors.secondaryContainer, colors.surfaceContainerHigh],
          ),
        ),
        child: Icon(
          Icons.movie_outlined,
          size: 36,
          color: colors.onSecondaryContainer.withValues(alpha: .58),
        ),
      ),
    );
  }
}
