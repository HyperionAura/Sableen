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
    if (full == 0) return '按需播放 $onDemand 集';
    return compact ? '正片$full集 · 按需$onDemand集' : '正片 $full 集 · 按需 $onDemand 集';
  }
  if (full > 0) {
    final total = drama.episodeCount;
    return total == null ? '正片 $full 集' : '正片 $full / $total 集';
  }
  if (canLoadEpisodes) return context.zh('打开加载分集', '開啟載入分集');
  if (counts.previewMs case final ms?) {
    final seconds = (ms / 1000).round();
    return context.zh('$seconds 秒预览', '$seconds 秒預覽');
  }
  return context.zh('暂无片源', '暫無片源');
}
