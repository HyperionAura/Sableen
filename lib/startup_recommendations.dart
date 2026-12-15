import 'dart:math' as math;

import 'episode_media.dart';
import 'search.dart';
import 'season_identity.dart';
import 'src/rust/api/library.dart';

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
    final candidates =
        <({Drama title, EpisodeChoice choice, int order, Set<String> tags})>[];
    final tagFrequency = <String, int>{};
    for (final (order, title) in catalog.indexed) {
      final choice = _preferredPremiere(editions(title));
      if (choice == null) continue;
      final tags = _tags(title);
      candidates.add((title: title, choice: choice, order: order, tags: tags));
      for (final tag in tags) {
        tagFrequency.update(tag, (count) => count + 1, ifAbsent: () => 1);
      }
    }

    final recentlySeen = <String>{};
    final engagement = <String, ({Drama title, double weight})>{};
    for (final entry in history) {
      if (entry.watchedMs <= 0 || entry.durationMs <= 0) continue;
      final title = titleById(entry.drama);
      if (title == null) continue;
      final series = _seriesKey(title);
      final age = math.max(0, now - entry.updated);
      if (age < _recency.inSeconds) recentlySeen.add(series);
      final watched = math.min(entry.watchedMs, entry.durationMs);
      // A short exposure should lower repeat priority without teaching the
      // profile to favor that genre. A completed short preview can contribute.
      if (watched <
          math.min(introLimit.inMilliseconds, entry.durationMs * .6)) {
        continue;
      }
      final fraction = watched / entry.durationMs;
      final weight =
          (watched / (entry.durationMs + 15000)) *
          (1 + fraction) *
          math.pow(.5, age / _recency.inSeconds);
      engagement[series] = (
        title: title,
        weight: (engagement[series]?.weight ?? 0) + weight,
      );
    }

    final tagWeights = <String, double>{};
    void addInterest(Drama title, double weight) {
      final tags = _tags(title);
      for (final tag in tags) {
        tagWeights.update(
          tag,
          (value) => value + weight / tags.length,
          ifAbsent: () => weight / tags.length,
        );
      }
    }

    for (final sample in engagement.values) {
      addInterest(sample.title, math.log(1 + sample.weight));
    }
    final favoriteSeries = <String>{};
    for (final id in favorites) {
      if (titleById(id) case final title?
          when favoriteSeries.add(_seriesKey(title))) {
        addInterest(title, 1);
      }
    }

    final scored =
        candidates.map((candidate) {
          final title = candidate.title;
          final choice = candidate.choice;
          final series = _seriesKey(title);
          final tags = candidate.tags;
          final source = _sourcePriority(choice);
          final affinity =
              tags.fold(0.0, (weight, tag) {
                final specificity =
                    1 +
                    math.log(
                      (candidates.length + 1) / (tagFrequency[tag]! + 1),
                    );
                return weight + (tagWeights[tag] ?? 0) * specificity;
              }) /
              math.sqrt(math.max(1, tags.length));
          return (
            series: series,
            choice: choice,
            // Full episodes rank ahead of previews. Within each group, show new
            // series before repeats and give comics priority.
            priority:
                (source > 0 ? 4 : 0) +
                (recentlySeen.contains(series) ? 0 : 2) +
                (isComic(title) ? 1 : 0),
            favorite: favoriteSeries.contains(series) ? 1 : 0,
            affinity: affinity,
            source: source,
            popularity: popularRank[title.id] ?? popularRank.length,
            order: candidate.order,
          );
        }).toList()..sort((a, b) {
          for (final comparison in [
            b.priority.compareTo(a.priority),
            b.favorite.compareTo(a.favorite),
            b.affinity.compareTo(a.affinity),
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
  static const _recency = Duration(days: 14);
  final List<EpisodeChoice> _choices;

  EpisodeChoice? get first => _choices.firstOrNull;

  EpisodeChoice? after(Drama current) {
    final index = _choices.indexWhere(
      (choice) => current.sharesSeries(choice.season),
    );
    return _choices.skip(index + 1).firstOrNull;
  }

  static String _seriesKey(Drama title) =>
      title.seriesGroup ??
      (title.seasonIdentity.key.isEmpty ? title.id : title.seasonIdentity.key);

  static Set<String> _tags(Drama title) => {
    for (final tag in title.tags)
      if (normalizeSearchText(tag) case final key when key.isNotEmpty) key,
  };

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
