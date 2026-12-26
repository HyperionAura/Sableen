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
    Map<String, int> skips = const {},
  }) {
    final strongest = <(String, String), ({Drama title, double weight})>{};
    for (final entry in history) {
      final title = titleById(entry.drama);
      if (title == null || entry.watchedMs <= 0 || entry.durationMs <= 0) {
        continue;
      }
      final age = math.max(0, now - entry.updated);
      final key = seriesKey(title);
      _exposure.update(
        key,
        (previous) => math.max(previous, _decay(age, 5)),
        ifAbsent: () => _decay(age, 5),
      );
      final watched = math.min(entry.watchedMs, entry.durationMs);
      if (watched < math.min(10000, entry.durationMs * .6)) continue;
      final weight =
          watched /
          (entry.durationMs + 15000) *
          (1 + watched / entry.durationMs) *
          (.65 * _decay(age, 4) + .35 * _decay(age, 35));
      final sample = (title.id, entry.episode);
      if (weight > (strongest[sample]?.weight ?? 0)) {
        strongest[sample] = (title: title, weight: weight);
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
    final skippedGenres = <String, ({int count, double weight})>{};
    for (final MapEntry(key: id, value: at) in skips.entries) {
      final title = titleById(id);
      final age = now - at;
      if (title == null || age < 0 || age >= skipRetention.inSeconds) continue;
      final key = seriesKey(title);
      final weight = _decay(age, 3);
      if (_skips.containsKey(key)) continue;
      _skips[key] = weight;
      for (final tag in _terms(title).tags) {
        skippedGenres.update(
          tag,
          (prior) => (count: prior.count + 1, weight: prior.weight + weight),
          ifAbsent: () => (count: 1, weight: weight),
        );
      }
    }
    for (final MapEntry(key: tag, value: signal) in skippedGenres.entries) {
      if (signal.count >= 2) _negative[tag] = math.min(1, signal.weight / 3);
    }
    if (_tags.isEmpty && _names.isEmpty) return;
    var count = 0;
    for (final candidate in candidates) {
      count++;
      final terms = _terms(candidate);
      _tags.count(terms.tags);
      _names.count(terms.names);
    }
    _tags.applyRarity(count);
    _names.applyRarity(count);
  }

  static const skipRetention = Duration(days: 14);
  static double _decay(int seconds, int days) =>
      math.pow(.5, seconds / (days * Duration.secondsPerDay)).toDouble();

  final _exposure = <String, double>{};
  final _skips = <String, double>{};
  final _negative = <String, double>{};
  final _favorites = <String>{};
  final _tags = _InterestWeights();
  final _names = _InterestWeights();
  final _cache = <String, _Terms>{};

  static String seriesKey(Drama title) =>
      title.seriesGroup ??
      (title.seasonIdentity.key.isEmpty ? title.id : title.seasonIdentity.key);

  double exposure(Drama title) => _exposure[seriesKey(title)] ?? 0;
  double skipPenalty(Drama title) {
    final skipped = _skips[seriesKey(title)] ?? 0.0;
    if (_negative.isEmpty) return skipped;
    var repeated = 0.0;
    for (final tag in _terms(title).tags) {
      repeated = math.max(repeated, _negative[tag] ?? 0);
    }
    return skipped + .55 * repeated;
  }

  bool favorited(Drama title) => _favorites.contains(seriesKey(title));

  _Terms _terms(Drama title) =>
      _cache.putIfAbsent(title.id, () => _Terms(title));

  double overlap(Drama left, Drama right) {
    if (seriesKey(left) == seriesKey(right)) return 1;
    final a = _terms(left), b = _terms(right);
    final tags = _common(a.tags, b.tags);
    final genre = tags == 0
        ? 0.0
        : tags / (a.tags.length + b.tags.length - tags);
    final words = _common(a.names, b.names);
    final name = words == 0
        ? 0.0
        : 2 * words / (a.names.length + b.names.length);
    return .8 * genre + .2 * name;
  }

  static int _common(Set<String> a, Set<String> b) {
    if (a.length > b.length) return _common(b, a);
    var count = 0;
    for (final term in a) {
      if (b.contains(term)) count++;
    }
    return count;
  }

  void _learn(Drama title, double weight) {
    final terms = _terms(title);
    final unit = weight / terms.norm;
    _tags.learn(terms.tags, unit);
    _names.learn(terms.names, unit * .35);
  }

  double affinity(Drama title) {
    if (_tags.isEmpty && _names.isEmpty) return 0;
    final terms = _terms(title);
    return (_tags.score(terms.tags) + .35 * _names.score(terms.names)) /
        terms.norm;
  }
}

class _Terms {
  _Terms(Drama title)
    : tags = {
        for (final tag in title.tags)
          if (normalizeSearchText(tag) case final key when key.isNotEmpty) key,
      },
      names = title.seasonIdentity.key.isEmpty
          ? const {}
          : titleBigrams(title.seasonIdentity.key);

  final Set<String> tags;
  final Set<String> names;
  late final norm = math.sqrt(math.max(1, tags.length + names.length));
}

// Only terms with positive evidence need a document frequency or logarithm.
class _InterestWeights {
  final _weights = <String, double>{};
  final _frequency = <String, int>{};
  bool get isEmpty => _weights.isEmpty;

  void learn(Set<String> terms, double unit) {
    for (final term in terms) {
      _weights[term] = (_weights[term] ?? 0) + unit;
    }
  }

  void count(Set<String> terms) {
    for (final term in terms) {
      if (_weights.containsKey(term)) {
        _frequency[term] = (_frequency[term] ?? 0) + 1;
      }
    }
  }

  void applyRarity(int count) {
    _weights.updateAll(
      (term, weight) =>
          weight * (1 + math.log((count + 1) / ((_frequency[term] ?? 0) + 1))),
    );
    _frequency.clear();
  }

  double score(Set<String> terms) {
    var total = 0.0;
    for (final term in terms) {
      total += _weights[term] ?? 0;
    }
    return total;
  }
}
