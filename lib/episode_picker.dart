import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'episode_media.dart';
import 'season_identity.dart';
import 'playback_labels.dart';
import 'player_sheet.dart';
import 'src/rust/api/discovery.dart';
import 'src/rust/api/library.dart';

export 'episode_media.dart' show EpisodeChoice;

class EpisodePicker extends StatefulWidget {
  const EpisodePicker({
    super.key,
    required this.drama,
    this.current,
    this.seasons = const [],
    this.editionsFor,
    this.history = const [],
    this.descriptionFor,
    this.castFor,
    this.onSelected,
    this.selectSeasonFirst = false,
    this.rotated = false,
  });

  final Drama drama;
  final int? current;
  final List<Drama> seasons;
  final List<Drama> Function(Drama)? editionsFor;
  final List<Progress> history;
  final String? Function(Drama)? descriptionFor;
  final Future<List<PublicCastMember>> Function(Drama)? castFor;
  final ValueChanged<EpisodeChoice>? onSelected;
  final bool selectSeasonFirst;
  final bool rotated;

  @override
  State<EpisodePicker> createState() => _EpisodePickerState();
}

class _EpisodePickerState extends State<EpisodePicker> {
  static const pageSize = 15;
  late Drama season = widget.drama;
  List<Episode> get episodes => season.episodes;
  List<String> get published =>
      season.publishedIds ?? [for (final episode in episodes) episode.id];
  int? get current => season.id == widget.drama.id ? widget.current : null;
  late int group = _currentGroup();
  late bool choosingSeason =
      widget.selectSeasonFirst && widget.seasons.length > 1;
  bool choosingGroup = false;

  int _currentGroup() {
    final index = current;
    return index == null || index < 0 || index >= episodes.length
        ? 0
        : math.max(0, published.indexOf(episodes[index].id)) ~/ pageSize;
  }

  Future<void> _copyTitle() async {
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: season.title));
      if (!mounted) return;
      message = context.tr('已复制剧名', '已複製劇名', 'Title copied');
    } on PlatformException {
      if (!mounted) return;
      message = context.tr(
        '无法访问剪贴板',
        '無法存取剪貼簿',
        'Could not access the clipboard',
      );
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _showDetails(String? description) {
    final drama = season;
    final cast = widget.castFor?.call(drama);
    showPlayerDialog<void>(
      context: context,
      rotated: widget.rotated,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: SelectableText(drama.title),
        content: SizedBox(
          width: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (description != null) SelectableText(description),
              if (cast != null)
                FutureBuilder<List<PublicCastMember>>(
                  future: cast,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return Text(
                        context.tr(
                          '暂时无法读取演职员',
                          '暫時無法讀取演職員',
                          'Could not load the credits',
                        ),
                      );
                    }
                    if (!snapshot.hasData) {
                      return const LinearProgressIndicator();
                    }
                    if (snapshot.requireData.isEmpty) {
                      return Text(
                        context.tr(
                          '暂无公开演职员信息',
                          '暫無公開演職員資料',
                          'No public credits available',
                        ),
                      );
                    }
                    return Column(
                      children: [
                        for (final person in snapshot.requireData)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(person.name),
                            subtitle: person.role.isEmpty
                                ? null
                                : Text(person.role),
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('关闭', '關閉', 'Close')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final order = published;
    final editions = widget.editionsFor?.call(season) ?? const <Drama>[];
    final files = {
      for (final (i, episode) in episodes.indexed)
        if (episode.needsHongguoAppStream ||
            episode.url.isNotEmpty &&
                (episode.isFullLength || episode.isPreview))
          episode.id: i,
    };
    final progressById = {
      for (final p in widget.history)
        if (p.drama == season.id) p.episode: p,
    };
    final start = group * pageSize;
    final selected = current;
    final description = widget.descriptionFor?.call(season);
    final onDemand = season.onDemandCount;
    final fullCount = season.fullEpisodes.length;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final allSeasons = context.tr('系列全季', '系列全季', 'All seasons');
    final heading = choosingSeason ? allSeasons : season.title;
    final countLabel = [
      if (season.episodeCount case final count?)
        context.tr('全 $count 集', '全 $count 集', 'Episodes: $count'),
      if (fullCount > 0)
        context.tr(
          '正片 $fullCount 集',
          '正片 $fullCount 集',
          'Full episodes: $fullCount',
        ),
      if (onDemand > 0)
        context.tr(
          '按需播放 $onDemand 集',
          '隨選播放 $onDemand 集',
          '$onDemand on demand',
        ),
    ].join(' · ');
    String range(int i) =>
        '${i * pageSize + 1}–${math.min((i + 1) * pageSize, order.length)}';
    return MotionIn(
      key: ValueKey((season.id, group, choosingSeason)),
      from: const Offset(0, 8),
      child: CustomScrollView(
        primary: false,
        shrinkWrap: true,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(20, 20, 20, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Tooltip(
                      message: heading,
                      excludeFromSemantics: true,
                      child: Text(
                        heading,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          height: 1.22,
                        ),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (!choosingSeason && countLabel.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Semantics(
                        container: true,
                        child: Text(
                          countLabel,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  if (!choosingSeason) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (order.length > pageSize)
                          FilledButton.tonal(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              shape: const StadiumBorder(),
                            ),
                            onPressed: () =>
                                setState(() => choosingGroup = !choosingGroup),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(child: Text(range(group))),
                                const SizedBox(width: 8),
                                AnimatedRotation(
                                  turns: choosingGroup ? .5 : 0,
                                  duration: TheaterMotion.duration(
                                    context,
                                    Durations.short4,
                                  ),
                                  curve: Easing.emphasizedDecelerate,
                                  child: const Icon(
                                    Icons.expand_more_rounded,
                                    size: 20,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (description != null || widget.castFor != null)
                          IconButton(
                            tooltip: context.tr(
                              '剧目简介',
                              '劇目簡介',
                              'Series details',
                            ),
                            icon: const Icon(Icons.info_outline_rounded),
                            onPressed: () => _showDetails(description),
                          ),
                        IconButton(
                          tooltip: context.tr('复制剧名', '複製劇名', 'Copy title'),
                          icon: const Icon(Icons.content_copy_rounded),
                          onPressed: _copyTitle,
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!choosingSeason && editions.length > 1)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final edition in editions)
                      ChoiceChip(
                        chipAnimationStyle: TheaterMotion.chip(context),
                        showCheckmark: false,
                        label: Text(
                          _editionLabel(
                            context,
                            edition,
                            primary: edition.id == editions.first.id,
                          ),
                        ),
                        selected: edition.id == season.id,
                        onSelected: (_) => setState(() {
                          season = edition;
                          group = _currentGroup();
                          choosingGroup = false;
                        }),
                      ),
                  ],
                ),
              ),
            ),
          if (widget.seasons.length > 1)
            SliverToBoxAdapter(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 12),
                  child: TextButton.icon(
                    onPressed: () =>
                        setState(() => choosingSeason = !choosingSeason),
                    icon: const Icon(Icons.collections_bookmark_outlined),
                    label: Text(
                      choosingSeason
                          ? context.tr('返回选集', '返回選集', 'Back to episodes')
                          : '${_seasonLabel(context, season.seasonIdentity.number)} · $allSeasons',
                    ),
                  ),
                ),
              ),
            ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
            sliver: choosingSeason
                ? SliverList.builder(
                    itemCount: widget.seasons.length,
                    itemBuilder: (context, index) {
                      final next = widget.seasons[index];
                      return ListTile(
                        selected: next.id == season.id,
                        trailing: Icon(
                          next.id == season.id
                              ? Icons.check_rounded
                              : Icons.video_library_outlined,
                        ),
                        title: Text(
                          next.seasonNumber == null
                              ? next.title
                              : '${_seasonLabel(context, next.seasonNumber!)} · ${next.title}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(episodeCoverageLabel(context, next)),
                        onTap: () => setState(() {
                          season = next;
                          group = _currentGroup();
                          choosingGroup = false;
                          choosingSeason = false;
                        }),
                      );
                    },
                  )
                : choosingGroup
                ? SliverGrid.builder(
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: MediaQuery.textScalerOf(context)
                          .scale(140),
                      mainAxisExtent: math.max(
                        48,
                        MediaQuery.textScalerOf(context).scale(18) + 20,
                      ),
                      crossAxisSpacing: 4,
                      mainAxisSpacing: 4,
                    ),
                    itemCount: (order.length + pageSize - 1) ~/ pageSize,
                    itemBuilder: (context, i) => OutlinedButton(
                      onPressed: () => setState(() {
                        group = i;
                        choosingGroup = false;
                      }),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: Text(
                        range(i),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                : order.isEmpty
                ? SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 24, 16, 32),
                      child: Semantics(
                        container: true,
                        child: Text(
                          context.tr('暂无片源', '暫無片源', 'No video available'),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  )
                : SliverList.builder(
                    itemCount: math.min(pageSize, order.length - start),
                    itemBuilder: (context, row) {
                      final id = order[start + row];
                      final index = files[id];
                      final preview =
                          index != null &&
                          episodes[index].isPreview &&
                          !episodes[index].needsHongguoAppStream;
                      final progress = progressById[id];
                      final hasProgress =
                          progress != null &&
                          index != null &&
                          !episodes[index].replacesShorterCut(progress) &&
                          !episodes[index].hasLongerHistory(progress);
                      final details = [
                        if (index == null)
                          context.tr(
                            '本集暂不可播',
                            '本集暫不可播',
                            'This episode is unavailable',
                          ),
                        if (preview) context.tr('播放片段', '播放片段', 'Preview'),
                        if (index != null &&
                            episodes[index].needsHongguoAppStream)
                          context.tr('按需播放', '隨選播放', 'On demand'),
                        if (hasProgress)
                          progress.completed
                              ? context.tr('已看完', '已看完', 'Watched')
                              : '${context.tr('续播', '續播', 'Resume')} ${playbackClock(progress.positionMs)}',
                      ];
                      return ListTile(
                        enabled: index != null,
                        selected: index != null && index == selected,
                        selectedTileColor: colors.secondaryContainer,
                        selectedColor: colors.onSecondaryContainer,
                        trailing: index == null
                            ? null
                            : Icon(
                                index == selected
                                    ? Icons.play_arrow_rounded
                                    : Icons.play_circle_outline,
                              ),
                        title: Text(
                          episodeDisplayTitle(
                            context,
                            index == null
                                ? '第${start + row + 1}集'
                                : episodes[index].title,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: details.isEmpty
                            ? null
                            : Text(details.join(' · ')),
                        onTap: index == null
                            ? null
                            : () {
                                final choice = (season: season, index: index);
                                final onSelected = widget.onSelected;
                                if (onSelected == null) {
                                  Navigator.pop(context, choice);
                                } else {
                                  onSelected(choice);
                                }
                              },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

String _seasonLabel(BuildContext context, int number) =>
    context.tr('第 $number 季', '第 $number 季', 'Season $number');

String _editionLabel(
  BuildContext context,
  Drama edition, {
  required bool primary,
}) {
  final name = primary ? context.tr('红果', '紅果', 'Hongguo') : 'FlickReels';
  final count = edition.episodeCount ?? edition.episodes.length;
  return context.tr('$name $count 集', '$name $count 集', '$name ($count)');
}
