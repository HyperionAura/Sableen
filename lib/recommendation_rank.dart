import 'dart:math';

import 'src/rust/api/library.dart';
import 'viewing_interests.dart';

typedef Recommendation<T> = ({Drama title, T item, int tier, double prior});

int recommendationDay(DateTime date) =>
    DateTime.utc(date.year, date.month, date.day).millisecondsSinceEpoch ~/
    Duration.millisecondsPerDay;

const _lookahead = 32;
const _history = 4;
const _comicsPerDrama = 4;

class _Scored<T> {
  _Scored(this.candidate, this.score)
    : series = ViewingInterests.seriesKey(candidate.title);

  final Recommendation<T> candidate;
  final String series;
  double score;

  // Only candidates inside the lookahead window allocate a ring. A title
  // that stays in contention compares once with each newly selected title.
  late final _similarities = List<double>.filled(_history, 0);
  int _compared = 0;
  int _lastSameSeries = -1;

  int compareTo(_Scored<T> other) {
    final tier = candidate.tier.compareTo(other.candidate.tier);
    return tier != 0 ? tier : score.compareTo(other.score);
  }

  double adjusted(List<Recommendation<T>> output, ViewingInterests interests) {
    if (output.isEmpty) return score;
    final start = max(0, output.length - _history);
    for (var i = max(start, _compared); i < output.length; i++) {
      final recent = output[i].title;
      final same = series == ViewingInterests.seriesKey(recent);
      if (same) _lastSameSeries = i;
      _similarities[i % _history] = same
          ? 1
          : interests.contentOverlap(candidate.title, recent);
    }
    _compared = output.length;
    var peak = 0.0, sum = 0.0;
    for (var i = start; i < output.length; i++) {
      final similarity = _similarities[i % _history];
      peak = max(peak, similarity);
      sum += similarity;
    }
    return score -
        1.65 * peak -
        .2 * sum -
        (_lastSameSeries >= start ? 1.2 : 0);
  }
}

List<Recommendation<T>> rankRecommendations<T>(
  Iterable<Recommendation<T>> candidates,
  ViewingInterests interests,
  Random random, {
  bool autoplay = false,
  String? previousSeries,
  bool Function(Drama)? mixComics,
}) {
  final pool = <_Scored<T>>[];
  var scale = .12;
  for (final candidate in candidates) {
    final affinity = interests.affinity(candidate.title);
    scale = max(scale, affinity);
    pool.add(_Scored(candidate, affinity));
  }
  final bySeries = mixComics == null ? null : <String, _Scored<T>>{};
  for (final row in pool) {
    final title = row.candidate.title;
    row.score =
        3.8 * row.score / scale +
        (interests.favorited(title) ? 1 : 0) -
        2.6 * interests.exposure(title) -
        2.2 * interests.skipPenalty(title) +
        row.candidate.prior +
        (autoplay
            ? -.9 * log(-log(max(1e-12, 1 - random.nextDouble())))
            : .28 * random.nextDouble());
    if (bySeries != null) {
      final best = bySeries[row.series];
      if (best == null || row.compareTo(best) > 0) bySeries[row.series] = row;
    }
  }
  if (bySeries != null) {
    pool
      ..clear()
      ..addAll(bySeries.values);
    bySeries.clear();
  }
  // Store the strongest candidate at the end. Removing a winner shifts at
  // most 31 references, even on a long chart.
  pool.sort((a, b) => a.compareTo(b));
  final output = <Recommendation<T>>[];
  void pick(List<_Scored<T>> queue) {
    final tier = queue.last.candidate.tier;
    var best = queue.length - 1;
    var bestScore = -double.infinity;
    final stop = max(0, queue.length - _lookahead);
    for (var i = best; i >= stop; i--) {
      final row = queue[i];
      if (row.candidate.tier != tier) break;
      if (output.isEmpty && row.series == previousSeries) continue;
      final score = row.adjusted(output, interests);
      if (score > bestScore) {
        bestScore = score;
        best = i;
      }
    }
    output.add(queue.removeAt(best).candidate);
  }

  if (mixComics == null) {
    while (pool.isNotEmpty) {
      pick(pool);
    }
    return output;
  }

  // For You is a selection. Single-channel views still list every season.
  // Never promote an unplayable web listing to meet the ratio.
  while (pool.isNotEmpty) {
    final tier = pool.last.candidate.tier;
    var start = pool.length - 1;
    while (start > 0 && pool[start - 1].candidate.tier == tier) {
      start--;
    }
    final comics = <_Scored<T>>[], dramas = <_Scored<T>>[];
    for (var i = start; i < pool.length; i++) {
      final row = pool[i];
      (mixComics(row.candidate.title) ? comics : dramas).add(row);
    }
    final groups = min(comics.length ~/ _comicsPerDrama, dramas.length);
    if (groups == 0) {
      // A sparse catalog must still be browsable.
      while (pool.length > start) {
        pick(pool);
      }
      continue;
    }
    pool.length = start;
    for (var group = 0; group < groups; group++) {
      for (var slot = 0; slot <= _comicsPerDrama; slot++) {
        pick(slot == _comicsPerDrama ~/ 2 ? dramas : comics);
      }
    }
  }
  return output;
}
