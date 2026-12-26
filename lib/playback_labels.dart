import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'episode_media.dart';
import 'src/rust/api/library.dart';

String episodeCoverageLabel(
  BuildContext context,
  Drama drama, {
  bool canLoadEpisodes = false,
  bool compact = false,
}) {
  final counts = drama.coverage;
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
