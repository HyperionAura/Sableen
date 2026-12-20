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
    loadSynopsis: () => library.synopsisFor(drama),
  ),
);

class _DramaDetails extends StatefulWidget {
  const _DramaDetails({
    required this.drama,
    required this.poster,
    required this.category,
    required this.canPlay,
    required this.loadSynopsis,
  });

  final Drama drama;
  final ImageProvider poster;
  final String category;
  final bool canPlay;
  final Future<String?> Function() loadSynopsis;

  @override
  State<_DramaDetails> createState() => _DramaDetailsState();
}

class _DramaDetailsState extends State<_DramaDetails> {
  late Future<String?> _synopsis = widget.loadSynopsis();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tags = {
      for (final tag in widget.drama.tags)
        if (tag.trim().isNotEmpty) tag.trim(),
    };
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: colors.secondaryContainer,
            borderRadius: const BorderRadiusDirectional.only(
              topStart: TheaterCorners.extraLarge,
              topEnd: TheaterCorners.extraLarge,
              bottomStart: TheaterCorners.large,
              bottomEnd: TheaterCorners.extraLarge,
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: TheaterCorners.panel,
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
                          color: colors.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.category,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.onSecondaryContainer,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Semantics(
                          header: true,
                          child: Text(
                            widget.drama.title,
                            style: theme.textTheme.titleLarge?.copyWith(
                              color: colors.onSecondaryContainer,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (tags.isNotEmpty) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final tag in tags)
                  DecoratedBox(
                    decoration: ShapeDecoration(
                      color: colors.tertiaryContainer,
                      shape: MaterialShapeBorder(
                        shape: MaterialShapes.pill,
                        squash: 1,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 7,
                      ),
                      child: Text(
                        tag,
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: colors.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                context.zh('剧情简介', '劇情簡介'),
                style: theme.textTheme.titleMedium,
              ),
              Text(
                context.zh('片方资料', '片方資料'),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          FutureBuilder<String?>(
            future: _synopsis,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return ExpressiveActivity(
                  label: context.zh('正在加载简介', '正在載入簡介'),
                );
              }
              if (snapshot.hasError) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(context.zh('暂时无法加载简介', '暫時無法載入簡介')),
                    TextButton(
                      onPressed: () =>
                          setState(() => _synopsis = widget.loadSynopsis()),
                      child: Text(context.zh('重试', '重試')),
                    ),
                  ],
                );
              }
              return SelectableText(
                snapshot.data ?? context.zh('片方暂未提供简介。', '片方暫未提供簡介。'),
                style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
              );
            },
          ),
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(context.zh('关闭', '關閉')),
                ),
                if (widget.canPlay)
                  FilledButton.icon(
                    onPressed: () => Navigator.pop(context, true),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(context.zh('打开剧目', '開啟劇目')),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
