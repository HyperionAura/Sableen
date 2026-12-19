import 'episode_media.dart';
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
    required Iterable<String> popular,
    required int now,
  }) {
    final popularRank = {for (final (rank, id) in popular.indexed) id: rank};
    final candidates = <({Drama title, EpisodeChoice choice, int order})>[];
    for (final (order, title) in catalog.indexed) {
      final choice = _preferredPremiere(editions(title));
      if (choice == null) continue;
      candidates.add((title: title, choice: choice, order: order));
    }
    final interests = ViewingInterests(
      candidates: candidates.map((item) => item.title),
      titleById: titleById,
      history: history,
      favorites: favorites,
      now: now,
    );

    final scored =
        candidates.map((candidate) {
          final title = candidate.title;
          final choice = candidate.choice;
          final source = _sourcePriority(choice);
          return (
            series: ViewingInterests.seriesKey(title),
            choice: choice,
            priority:
                (source > 0 ? 2 : 0) + (interests.recentlySeen(title) ? 0 : 1),
            favorite: interests.favorited(title) ? 1 : 0,
            affinity: interests.affinity(title),
            comic: isComic(title) ? 1 : 0,
            source: source,
            popularity: popularRank[title.id] ?? popularRank.length,
            order: candidate.order,
          );
        }).toList()..sort((a, b) {
          for (final comparison in [
            b.priority.compareTo(a.priority),
            b.favorite.compareTo(a.favorite),
            b.affinity.compareTo(a.affinity),
            b.comic.compareTo(a.comic),
            b.source.compareTo(a.source),
            a.popularity.compareTo(b.popularity),
          ]) {
            if (comparison != 0) return comparison;
          }
          return a.order.compareTo(b.order);
        });
    final addedSeries = <String>{};
    return StartupRecommendations._([
      for (final item in scored)
        if (addedSeries.add(item.series)) item.choice,
    ]);
  }

  static const introLimit = Duration(seconds: 10);
  final List<EpisodeChoice> _choices;

  EpisodeChoice? get first => _choices.firstOrNull;

  EpisodeChoice? after(Drama current) {
    final index = _choices.indexWhere(
      (choice) => current.sharesSeries(choice.season),
    );
    return _choices.skip(index + 1).firstOrNull;
  }

  static int _sourcePriority(EpisodeChoice choice) {
    final episode = choice.season.episodes[choice.index];
    if (episode.isFullLength) return 2;
    return episode.needsHongguoAppStream ? 1 : 0;
  }

  static EpisodeChoice? _preferredPremiere(Iterable<Drama> editions) {
    EpisodeChoice? fallback;
    for (final edition in editions) {
      final index = _premiere(edition);
      if (index == null) continue;
      final choice = (season: edition, index: index);
      if (_sourcePriority(choice) == 2) return choice;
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
    final index = drama.episodes.indexWhere((e) => e.id == id && e.isPreview);
    return index < 0 ? null : index;
  }
}
