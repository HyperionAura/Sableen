import 'episode_media.dart';
import 'hongguo_session.dart';
import 'native_stream.dart';
import 'src/rust/api/hongguo.dart';
import 'src/rust/api/library.dart';

/// Loads the public episode list or falls back to the signed App detail API.
Future<Drama> hydrateHongguoSeries(Drama drama) async {
  final apiRoute = await systemMediaRoute(hongguoOrigin);
  final series = await hongguoSession.run<HongguoSeries>(
    (profile) => loadHongguoSeries(
      profileJson: profile,
      seriesId: drama.id,
      proxyRoute: apiRoute,
    ).timeout(const Duration(seconds: 75)),
    (value) => value.profileJson,
  );
  final existing = {for (final episode in drama.episodes) episode.id: episode};
  final episodes = <Episode>[];
  final published = <String>[];
  for (final episode in series.episodes) {
    published.add(episode.id);
    final current = existing[episode.id];
    if (!episode.playable && current?.isFullLength != true) continue;
    episodes.add(
      current != null && (current.isFullLength || current.isPreview)
          ? current
          : Episode(id: episode.id, title: episode.title, url: ''),
    );
  }
  if (episodes.isEmpty) {
    throw const FormatException('No playable episodes in this series');
  }
  return Drama(
    id: drama.id,
    title: series.title.isEmpty || series.title == drama.id
        ? drama.title
        : series.title,
    tags: drama.tags,
    cover: drama.cover,
    seriesGroup: drama.seriesGroup,
    seasonNumber: drama.seasonNumber,
    episodeCount: series.episodeCount,
    publishedIds: published,
    episodes: episodes,
  );
}
