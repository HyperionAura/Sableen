import 'dart:math';

import 'episode_media.dart';
import 'recommendation_rank.dart';
import 'season_identity.dart';
import 'src/rust/api/library.dart';
import 'viewing_interests.dart';

class StartupRecommendations {
  StartupRecommendations._(this._choices);

  factory StartupRecommendations({
    required Iterable<Drama> catalog,
    required Iterable<Drama> Function(Drama) editions,
    required bool Function(Drama) isComic,
    required Drama? Function(String) titleById,
    required Iterable<Progress> history,
    required Set<String> favorites,
    required Map<String, int> popularRank,
    required int now,
    Random? random,
    String? previousSeries,
    Map<String, int> skips = const {},
  }) {
    final rng = random ?? Random();
    final bySeries = <String, ({Drama title, EpisodeChoice choice})>{};
    for (final title in catalog) {
      final choice = _preferredPremiere(editions(title));
      if (choice == null) continue;
      final series = ViewingInterests.seriesKey(title);
      final previous = bySeries[series];
      if (previous == null ||
          _sourcePriority(choice) > _sourcePriority(previous.choice)) {
        bySeries[series] = (title: title, choice: choice);
      }
    }
    final interests = ViewingInterests(
      candidates: bySeries.values.map((item) => item.title),
      titleById: titleById,
      history: history,
      favorites: favorites,
      now: now,
      skips: skips,
    );

    final ranked = rankRecommendations<EpisodeChoice>(
      bySeries.values.map((entry) {
        final source = _sourcePriority(entry.choice);
        final rank = popularRank[entry.title.id];
        return (
          title: entry.title,
          item: entry.choice,
          tier: min(source, 2),
          prior:
              (source == 3 ? .65 : 0) +
              (isComic(entry.title) ? .12 : 0) +
              (rank == null ? 0 : .35 / (1 + rank / 8)),
        );
      }),
      interests,
      rng,
      autoplay: true,
      previousSeries: previousSeries,
    );
    return StartupRecommendations._([for (final row in ranked) row.item]);
  }

  static const introLimit = Duration(seconds: 10);
  final List<EpisodeChoice> _choices;

  EpisodeChoice? get first => _choices.firstOrNull;

  // The player usually traverses this list sequentially. Resolve the exact
  // edition first, falling back to series identity for a changed edition.
  late final _indices = {
    for (final (i, choice) in _choices.indexed) choice.season.id: i,
  };
  int _indexOf(Drama current) =>
      _indices[current.id] ??
      _choices.indexWhere((choice) => current.sharesSeries(choice.season));

  EpisodeChoice? after(Drama current) {
    final next = _indexOf(current) + 1;
    return next < _choices.length ? _choices[next] : null;
  }

  EpisodeChoice? before(Drama current) {
    final index = _indexOf(current);
    return index <= 0 ? null : _choices[index - 1];
  }

  static int _sourcePriority(EpisodeChoice choice) {
    final episode = choice.season.episodes[choice.index];
    if (episode.isFullLength) return 3;
    if (episode.hasHongguoPublicVideo) return 2;
    return episode.isPreview ? 1 : 0;
  }

  static EpisodeChoice? _preferredPremiere(Iterable<Drama> editions) {
    EpisodeChoice? fallback;
    for (final edition in editions) {
      final index = _premiere(edition);
      if (index == null) continue;
      final choice = (season: edition, index: index);
      if (_sourcePriority(choice) == 3) return choice;
      if (fallback == null ||
          _sourcePriority(choice) > _sourcePriority(fallback)) {
        fallback = choice;
      }
    }
    return fallback;
  }

  static int? _premiere(Drama drama) {
    final first = drama.boundaryEpisode(first: true);
    if (first != null) return first;
    final ids = drama.publishedIds;
    final id = ids == null ? drama.episodes.firstOrNull?.id : ids.firstOrNull;
    if (id == null) return null;
    final index = drama.episodeIndex(id, hint: 0);
    return index >= 0 && drama.episodes[index].isPreview ? index : null;
  }
}
