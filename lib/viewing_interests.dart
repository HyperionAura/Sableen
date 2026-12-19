import 'dart:math' as math;

import 'search.dart';
import 'season_identity.dart';
import 'src/rust/api/library.dart';

/// A local interest profile shared by discovery and premiere selection.
class ViewingInterests {
  ViewingInterests({
    required Iterable<Drama> candidates,
    required Drama? Function(String) titleById,
    required Iterable<Progress> history,
    required Iterable<String> favorites,
    required int now,
  }) {
    final strongest = <(String, String), ({Drama title, double weight})>{};
    for (final entry in history) {
      final title = titleById(entry.drama);
      if (title == null || entry.watchedMs <= 0 || entry.durationMs <= 0) {
        continue;
      }
      final age = math.max(0, now - entry.updated);
      if (age < _halfLife) _recent.add(seriesKey(title));
      final watched = math.min(entry.watchedMs, entry.durationMs);
      if (watched < math.min(10000, entry.durationMs * .6)) continue;
      final weight =
          watched /
          (entry.durationMs + 15000) *
          (1 + watched / entry.durationMs) *
          math.pow(.5, age / _halfLife);
      final key = (title.id, entry.episode);
      if (weight > (strongest[key]?.weight ?? 0)) {
        strongest[key] = (title: title, weight: weight);
      }
    }
    // Compress total evidence by series, so binging a long series contributes
    // without letting the number of episodes overwhelm the rest of the profile.
    final engagement = <String, ({Drama title, double weight})>{};
    for (final sample in strongest.values) {
      final key = seriesKey(sample.title);
      engagement[key] = (
        title: sample.title,
        weight: (engagement[key]?.weight ?? 0) + sample.weight,
      );
    }
    for (final sample in engagement.values) {
      _learn(sample.title, math.log(1 + sample.weight));
    }
    for (final id in favorites) {
      if (titleById(id) case final title?
          when _favorites.add(seriesKey(title))) {
        _learn(title, 1);
      }
    }
    for (final candidate in candidates) {
      _count++;
      for (final feature in _features(candidate).keys) {
        _frequency.update(feature, (n) => n + 1, ifAbsent: () => 1);
      }
    }
  }

  static const _halfLife = 21 * Duration.secondsPerDay;
  final _recent = <String>{};
  final _favorites = <String>{};
  final _weights = <String, double>{};
  final _frequency = <String, int>{};
  final _cache = <String, Map<String, double>>{};
  int _count = 0;

  static String seriesKey(Drama title) =>
      title.seriesGroup ??
      (title.seasonIdentity.key.isEmpty ? title.id : title.seasonIdentity.key);

  bool recentlySeen(Drama title) => _recent.contains(seriesKey(title));
  bool favorited(Drama title) => _favorites.contains(seriesKey(title));

  Map<String, double> _features(Drama title) =>
      _cache.putIfAbsent(title.id, () {
        return {
          for (final tag in title.tags)
            if (normalizeSearchText(tag) case final key when key.isNotEmpty)
              'tag:$key': 1,
          for (final word in titleBigrams(title.seasonIdentity.key))
            'name:$word': .35,
        };
      });

  void _learn(Drama title, double weight) {
    final features = _features(title);
    final norm = math.sqrt(math.max(1, features.length));
    for (final MapEntry(key: feature, value: strength) in features.entries) {
      _weights.update(
        feature,
        (prior) => prior + weight * strength / norm,
        ifAbsent: () => weight * strength / norm,
      );
    }
  }

  double affinity(Drama title) {
    if (_weights.isEmpty) return 0;
    final features = _features(title);
    var total = 0.0;
    for (final MapEntry(key: feature, value: strength) in features.entries) {
      final learned = _weights[feature];
      if (learned == null) continue;
      final rarity =
          1 + math.log((_count + 1) / ((_frequency[feature] ?? 0) + 1));
      total += learned * rarity * strength;
    }
    return total / math.sqrt(math.max(1, features.length));
  }
}
