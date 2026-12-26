import 'episode_media.dart';
import 'hongguo_public.dart';
import 'hongguo_session.dart';
import 'native_stream.dart';
import 'src/rust/api/hongguo.dart';
import 'src/rust/api/library.dart';

Future<Drama?> loadPublicPremiere(Drama title, {String? resumeId}) =>
    hongguoPublicPages.premiere(title, systemMediaRoute, resumeId: resumeId);

Future<Drama> hydrateHongguoSeries(Drama drama) async {
  final series = await _loadSeries(drama.id)
      .timeout(const Duration(seconds: 75));
  final existing = {
    for (final episode in drama.catalogFiles) episode.id: episode,
  };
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

Future<HongguoSeries> _loadSeries(String id) async {
  final published = await loadHongguoPublicSeries(seriesId: id);
  if (published != null) return published;
  final route = await systemMediaRoute(hongguoOrigin);
  final profile = await loadHongguoProfile(route);
  return loadHongguoAppSeries(
    profileJson: profile,
    seriesId: id,
    proxyRoute: route,
  );
}
