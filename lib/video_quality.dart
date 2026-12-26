import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'design.dart';
import 'episode_media.dart';
import 'playback_source.dart';
import 'player_sheet.dart';
import 'src/rust/api/library.dart';

String? videoQualityLabel(int width, int height) =>
    width > 0 && height > 0 ? '${math.min(width, height)}P' : null;

/// Prefer the largest usable short edge at or below the target. A manual
/// switch must match exactly, even when only a single rendition exists.
T? selectRendition<T extends Object>(
  Iterable<T> options,
  int target,
  int Function(T) shortEdge, {
  bool exact = false,
  bool Function(T)? isCurrent,
}) {
  T? best;
  var bestEdge = 0;
  for (final option in options) {
    final edge = shortEdge(option);
    if (edge <= 0 || exact && edge != target) continue;
    if (best == null ||
        (bestEdge > target && edge < bestEdge) ||
        (edge <= target && edge > bestEdge) ||
        (edge == bestEdge && isCurrent?.call(option) == true)) {
      best = option;
      bestEdge = edge;
    }
  }
  return best;
}

/// Apply the same short-edge policy as the on-demand resolver. Only switch
/// between known encodings of the complete cut, never from a preview.
Episode preferredEncoding(Episode episode, int preferred) {
  final files = episode.encodings;
  if (files == null || files.length < 2 || !episode.isFullLength) {
    return episode;
  }
  final best = selectRendition(
    files,
    preferred,
    (file) => math.min(file.width, file.height),
    isCurrent: (file) => file.sha256 == episode.sha256,
  );
  return best == null || best.sha256 == episode.sha256
      ? episode
      : episode.withEncoding(best);
}

class QualityChoice {
  const QualityChoice(
    this.width,
    this.height, {
    required this.selected,
    this.file,
    this.track,
  });

  final int width;
  final int height;
  final bool selected;
  final VideoEncoding? file;
  final VideoTrack? track;
  int get shortEdge => math.min(width, height);
  String get size => '$width×$height';
}

List<QualityChoice> videoQualities({
  required Episode episode,
  required PlaybackSource? source,
  required int width,
  required int height,
  required List<VideoTrack> tracks,
}) {
  // An app-backed full episode can share its catalog entry with a short
  // preview. Those preview files must never replace the playing episode.
  if (source != null &&
      (episode.needsHongguoAppStream || source.qualities.isNotEmpty)) {
    return [
      for (final size in source.qualities)
        QualityChoice(
          size.width,
          size.height,
          selected: math.min(size.width, size.height) == source.selected,
        ),
    ];
  }
  final choices = <(int, int), QualityChoice>{};
  for (final track in tracks) {
    final w = track.w ?? 0, h = track.h ?? 0;
    if (track.image == true || track.albumart == true || w <= 0 || h <= 0) {
      continue;
    }
    choices.putIfAbsent(
      (w, h),
      () => QualityChoice(
        w,
        h,
        selected: (w, h) == (width, height),
        track: track,
      ),
    );
  }
  final multiTrack = choices.length > 1;
  for (final file in episode.encodings ?? const <VideoEncoding>[]) {
    final size = (file.width, file.height);
    if (file.width <= 0 || file.height <= 0 || choices.containsKey(size)) {
      continue;
    }
    choices[size] = QualityChoice(
      file.width,
      file.height,
      selected:
          !multiTrack &&
          file.sha256 == episode.sha256 &&
          !choices.values.any((c) => c.selected),
      file: file,
    );
  }
  return choices.values.toList()
    ..sort((a, b) => b.shortEdge.compareTo(a.shortEdge));
}

Future<QualityChoice?> showVideoQuality({
  required BuildContext context,
  required Player player,
  required Episode episode,
  required PlaybackSource? source,
  required bool rotated,
}) async {
  final state = player.state;
  final width = state.width ?? 0, height = state.height ?? 0;
  final choices = videoQualities(
    episode: episode,
    source: source,
    width: width,
    height: height,
    tracks: kIsWeb ? const [] : state.tracks.video,
  );
  if ((width <= 0 || height <= 0) && choices.isEmpty) return null;
  final current = width > 0 && height > 0
      ? '$width×$height'
      : (choices.where((choice) => choice.selected).firstOrNull ??
                choices.first)
            .size;
  return showPlayerSheet<QualityChoice>(
    context: context,
    rotated: rotated,
    maxHeightRatio: .82,
    builder: (ctx) => QualityPicker(choices: choices, current: current),
  );
}

class QualityPicker extends StatelessWidget {
  const QualityPicker({
    super.key,
    required this.choices,
    required this.current,
  });

  final List<QualityChoice> choices;
  final String current;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return ListView(
      shrinkWrap: true,
      primary: false,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      children: [
        ListTile(
          title: Text(
            context.tr('清晰度', '畫質', 'Video quality'),
            style: theme.textTheme.titleLarge,
          ),
          subtitle: Text(
            choices.length < 2
                ? context.tr(
                    '本集仅提供 $current',
                    '本集僅提供 $current',
                    'Only $current is available for this episode',
                  )
                : context.tr(
                    '正在播放 $current',
                    '正在播放 $current',
                    'Playing at $current',
                  ),
          ),
        ),
        if (choices.length > 1)
          for (final (i, choice) in choices.indexed)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Material(
                color: choice.selected
                    ? colors.secondaryContainer
                    : colors.surfaceContainerHigh,
                borderRadius: BorderRadius.vertical(
                  top: i == 0
                      ? TheaterCorners.largeIncreased
                      : TheaterCorners.extraSmall,
                  bottom: i == choices.length - 1
                      ? TheaterCorners.largeIncreased
                      : TheaterCorners.extraSmall,
                ),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  key: ValueKey('quality-${choice.shortEdge}'),
                  minTileHeight: 60,
                  title: Wrap(
                    spacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '${choice.shortEdge}P',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        choice.size,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: choice.selected
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  selected: choice.selected,
                  selectedColor: colors.onSecondaryContainer,
                  trailing: choice.selected
                      ? const Icon(Icons.check_circle_rounded)
                      : null,
                  onTap: () => Navigator.pop(context, choice),
                ),
              ),
            ),
      ],
    );
  }
}
