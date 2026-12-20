import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'expressive_activity.dart';
import 'library.dart';
import 'player_sheet.dart';
import 'src/rust/api/library.dart';

Future<bool?> showDramaDetails({
  required BuildContext context,
  required Library library,
  required Drama drama,
  required ImageProvider poster,
  required String category,
  required bool canPlay,
}) => showPlayerSheet<bool>(
  context: context,
  rotated: false,
  sidePanel: true,
  fitContent: true,
  builder: (_) => _DramaDetails(
    drama: drama,
    poster: poster,
    category: category,
    canPlay: canPlay,
    library: library,
  ),
);

class _DramaDetails extends StatefulWidget {
  const _DramaDetails({
    required this.drama,
    required this.poster,
    required this.category,
    required this.canPlay,
    required this.library,
  });

  final Drama drama;
  final ImageProvider poster;
  final String category;
  final bool canPlay;
  final Library library;

  @override
  State<_DramaDetails> createState() => _DramaDetailsState();
}

class _DramaDetailsState extends State<_DramaDetails> {
  late Future<DramaDetailsData> _details = widget.library.detailsFor(
    widget.drama,
  );

  @override
  Widget build(BuildContext context) =>
      FutureBuilder(future: _details, builder: _buildContent);

  Widget _buildContent(
    BuildContext context,
    AsyncSnapshot<DramaDetailsData> snapshot,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final details =
        snapshot.data ?? widget.library.localDetailsFor(widget.drama);
    final count = details.episodeCount;
    final season = widget.drama.seasonNumber;
    final synopsis = details.synopsis;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: colors.surfaceContainerHigh,
            borderRadius: TheaterCorners.panel,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image(
                      image: widget.poster,
                      width: 64,
                      height: 92,
                      fit: BoxFit.cover,
                      excludeFromSemantics: true,
                      errorBuilder: (_, _, _) => SizedBox(
                        width: 64,
                        height: 92,
                        child: Icon(
                          Icons.movie_outlined,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Semantics(
                          header: true,
                          child: Text(
                            widget.drama.title,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        DefaultTextStyle.merge(
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                          child: Wrap(
                            spacing: 10,
                            runSpacing: 4,
                            children: [
                              Text(widget.category),
                              if (season != null)
                                Text(
                                  context.tr(
                                    '第 $season 季',
                                    '第 $season 季',
                                    'Season $season',
                                  ),
                                ),
                              if (count != null && count > 0)
                                Text(
                                  context.tr(
                                    '$count 集',
                                    '$count 集',
                                    'Episodes: $count',
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (details.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final tag in details.tags)
                  Semantics(
                    label: tag,
                    excludeSemantics: true,
                    child: Chip(
                      label: Text(tag),
                      labelStyle: theme.textTheme.labelMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Semantics(
            header: true,
            child: Text(
              context.tr('剧情简介', '劇情簡介', 'Synopsis'),
              style: theme.textTheme.titleMedium,
            ),
          ),
          const SizedBox(height: 8),
          if (synopsis != null)
            SelectionArea(
              child: Text(
                synopsis,
                style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
              ),
            )
          else if (snapshot.connectionState != ConnectionState.done)
            ExpressiveActivity(
              label: context.tr('正在加载简介', '正在載入簡介', 'Loading synopsis'),
            )
          else if (snapshot.hasError) ...[
            Text(
              context.tr('暂时无法加载简介', '暫時無法載入簡介', 'Could not load the synopsis'),
            ),
            TextButton(
              onPressed: () => setState(
                () => _details = widget.library.detailsFor(widget.drama),
              ),
              child: Text(context.tr('重试', '重試', 'Retry')),
            ),
          ] else
            Text(
              context.tr(
                '片方暂未提供简介。',
                '片方暫未提供簡介。',
                'The publisher has not provided a synopsis.',
              ),
            ),
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(context.tr('关闭', '關閉', 'Close')),
                ),
                if (widget.canPlay)
                  FilledButton.icon(
                    onPressed: () => Navigator.pop(context, true),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(context.tr('打开剧目', '開啟劇目', 'Open series')),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
