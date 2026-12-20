import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'episode_media.dart';
import 'src/rust/api/library.dart';

// Hydration replaces a Drama instance. Keep its derived counts only as long
// as the instance lives, and localize the label for the current view.
typedef _Coverage = ({int full, int demand, int? previewMs});
final _coverage = Expando<_Coverage>();

_Coverage _countEpisodes(Drama drama) {
  var full = 0, demand = 0;
  int? previewMs;
  for (final episode in drama.episodes) {
    if (episode.isFullLength) full++;
    if (episode.needsHongguoAppStream) demand++;
    if (previewMs == null && episode.isPreview) previewMs = episode.durationMs;
  }
  return (full: full, demand: demand, previewMs: previewMs);
}

String episodeCoverageLabel(
  BuildContext context,
  Drama drama, {
  bool canLoadEpisodes = false,
  bool compact = false,
}) {
  final counts = _coverage[drama] ??= _countEpisodes(drama);
  final full = counts.full;
  final onDemand = counts.demand;
  if (onDemand > 0) {
    if (full == 0) {
      return context.tr(
        '按需播放 $onDemand 集',
        '隨選播放 $onDemand 集',
        '$onDemand on demand',
      );
    }
    return compact
        ? context.tr(
            '正片$full集 · 按需$onDemand集',
            '正片$full集 · 隨選$onDemand集',
            '$full full · $onDemand on demand',
          )
        : context.tr(
            '正片 $full 集 · 按需 $onDemand 集',
            '正片 $full 集 · 隨選 $onDemand 集',
            '$full full · $onDemand on demand',
          );
  }
  if (full > 0) {
    final total = drama.episodeCount;
    return total == null
        ? context.tr('正片 $full 集', '正片 $full 集', 'Full episodes: $full')
        : context.tr(
            '正片 $full / $total 集',
            '正片 $full / $total 集',
            '$full of $total full episodes',
          );
  }
  if (canLoadEpisodes) {
    return context.tr('打开加载分集', '開啟載入分集', 'Open to load episodes');
  }
  if (counts.previewMs case final ms?) {
    final seconds = (ms / 1000).round();
    return context.tr('$seconds 秒预览', '$seconds 秒預覽', '${seconds}s preview');
  }
  return context.tr('暂无片源', '暫無片源', 'No video available');
}

final _genericEpisode = RegExp(r'^第(\d+)集$');

String episodeDisplayTitle(BuildContext context, String title) {
  final number = _genericEpisode.firstMatch(title)?.group(1);
  return number == null ? title : context.tr(title, title, 'Episode $number');
}
