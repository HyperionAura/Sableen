import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/episode_media.dart';
import 'package:sableen/library.dart';
import 'package:sableen/playback_prefetch.dart';
import 'package:sableen/playback_prefetch_native.dart';
import 'package:sableen/playback_source.dart';
import 'package:sableen/src/rust/api/library.dart';
import 'package:sableen/src/rust/api/theater.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Disk extends Fake implements SharedPreferencesAsync {}

Drama _series(String id, int count, {int? season}) => Drama(
  id: id,
  title: id,
  tags: const [],
  seriesGroup: season == null ? null : 'series',
  seasonNumber: season,
  episodes: [
    for (var i = 1; i <= count; i++)
      Episode(
        id: '$id$i',
        title: '$i',
        url: 'https://example.org/$id$i.mp4',
        durationMs: 100000,
        listedMs: 100000,
      ),
  ],
);

class _Library extends Library {
  _Library() : super(_Disk());
  final related = _series('other', 4);
  final recommendations = <List<String>>[];
  @override
  Future<Drama?> nextDrama(
    Drama from,
    Set<String> playedInSession, {
    required bool Function() active,
  }) async {
    recommendations.add(playedInSession.toList());
    return related;
  }
}

class _Media implements BufferedMedia {
  _Media(this.url);
  @override
  final String url;
  @override
  PlaybackSource? get source => null;
  final targets = <int>[];
  final primes = <bool>[];
  int closes = 0;
  Completer<bool>? part;

  @override
  Future<bool> fill(int percent, {bool warmup = false}) async {
    targets.add(percent);
    primes.add(warmup);
    return part?.future ?? true;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

class _Retainable extends _Media implements RetainableMedia {
  _Retainable(super.url);
  int detaches = 0;
  @override
  bool get canRetain => true;
  @override
  void detach() => detaches++;
}

void main() {
  late _Library library;
  late Drama series;
  late PlaybackPrefetch queue;
  late Map<String, _Media> media;
  late bool available;
  Future<void> drain() => Future<void>.delayed(Duration.zero);
  Future<BufferedMedia?> select(Drama season, int index, {int edge = 0}) =>
      queue.select((season: season, index: index), {season.id}, edge);

  setUp(() async {
    library = _Library();
    available = true;
    series = _series('a', 6);
    media = {};
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, request) async =>
          media[episode.id] = _Media(episode.id),
      canRun: () => available,
    );
    await select(series, 0);
  });
  tearDown(() => queue.cancel());

  test('retired catalog lookups share the prefetch limit', () async {
    final pending = <Completer<EpisodeChoice?>>[];
    queue = PlaybackPrefetch(
      resolve: (from, played, active) {
        final lookup = Completer<EpisodeChoice?>();
        pending.add(lookup);
        return lookup.future;
      },
      canRun: () => available,
      prepare: (file, _) async => media[file.id] = _Media(file.id),
    );
    for (var i = 0; i < 40; ++i) {
      await select(series, i % series.episodes.length);
      queue.update(80, 100);
      await drain();
    }
    expect(pending, hasLength(2));
    pending.first.complete((season: series, index: 1));
    await drain();
    expect(media, isEmpty);
    queue.update(80, 100);
    await drain();
    expect(pending, hasLength(3));
    pending.last.complete((season: series, index: 4));
    await drain();
    expect(media.keys, ['a5']);
    queue.cancel();
    for (final request in pending.where((p) => !p.isCompleted)) {
      request.complete(null);
    }
    await drain();
    expect(media['a5']!.closes, 1);
  });

  for (final slowLookup in [true, false]) {
    test(
      'rapid changes bound outstanding ${slowLookup ? 'lookups' : 'writes'} and resume after cancellation',
      () async {
        final requests = <PlaybackRequest>[];
        final pending = <Completer<void>>[];
        series = _series('a', 8);
        queue = PlaybackPrefetch(
          resolve: library.followingEpisode,
          canRun: () => available,
          prepare: (episode, request) async {
            requests.add(request);
            final item = media[episode.id] = _Media(episode.id);
            final gate = Completer<void>();
            pending.add(gate);
            if (slowLookup) {
              await gate.future;
            } else {
              item.part = Completer<bool>()
                ..complete(gate.future.then((_) => true));
            }
            return item;
          },
        );
        void update(int i) => queue.update(
          2,
          100,
          earlyEpisodes: [(season: series, index: i + 1)],
        );
        for (var i = 0; i < 8; i += 2) {
          await select(series, i);
          update(i);
          await drain();
        }
        expect(
          requests.where((r) => r.active()),
          hasLength(slowLookup ? 0 : 1),
        );
        if (slowLookup) {
          expect(requests, hasLength(2));
        } else {
          expect(media.values.where((m) => m.targets.isNotEmpty), hasLength(2));
        }
        pending.first.complete();
        await drain();
        update(6);
        await drain();
        expect(media['a8'], isNotNull);
        if (!slowLookup) expect(media['a8']!.targets, [10]);
        queue.cancel();
        for (final gate in pending.skip(1)) {
          gate.complete();
        }
        await drain();
        expect(media.values.map((item) => item.closes), everyElement(1));
      },
    );
  }

  test(
    '540p warmup and staged writes follow an explicit quality change',
    () async {
      final requests = <int>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          requests.add(request.shortEdge);
          return media[episode.id] = _Media(episode.id);
        },
        canRun: () => true,
      );
      await select(series, 0, edge: defaultPlaybackShortEdge);
      queue.update(5, 100, earlyEpisodes: [(season: series, index: 1)]);
      await drain();
      expect(requests, [540]);
      final old = media['a2']!;
      expect(old.primes, [true]);
      expect(await select(series, 0, edge: 720), isNull);
      expect(old.closes, 1);
      queue.update(50, 100);
      await drain();
      expect(requests, [540, 720, 720, 720]);
      expect(media['a2']!.targets, [30]);
    },
  );

  test(
    'a chart premiere can warm its website video while App lookup is deferred',
    () async {
      const chart = Drama(
        id: '12345',
        title: '在线作品',
        tags: [],
        publishedIds: ['23456'],
        episodes: [Episode(id: '23456', title: '第1集', url: '')],
      );
      final requests = <PlaybackRequest>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        canRun: () => true,
        prepare: (episode, request) async {
          requests.add(request);
          return media[episode.id] = _Media(episode.id);
        },
      );
      await select(series, 0);
      queue.deferHongguo(const Duration(minutes: 1));
      queue.update(1, 100, swipe: (season: chart, index: 0));
      await drain();
      expect(requests.single.publicOnly, isTrue);
      expect(requests.single.publication, (seriesId: chart.id, number: 1));
      final ready = await select(chart, 0);
      expect(ready, same(media['23456']));
      await ready!.close();
    },
  );

  test(
    'a cooldown defers app lookups but keeps public media and queue order',
    () async {
      const app = Drama(
        id: 'test',
        title: 'test',
        tags: [],
        episodes: [
          Episode(id: '11111', title: '1', url: ''),
          Episode(id: '22222', title: '2', url: ''),
          Episode(id: '33333', title: '3', url: ''),
          Episode(
            id: '44444',
            title: '4',
            url: 'https://hongguoduanju.com/video/public/v1_abcdefgh/360p.mp4',
            page: 'https://hongguoduanju.com/player/12345',
            durationMs: 10000,
            listedMs: 100000,
            bytes: 12345,
            sha256: 'sha',
          ),
        ],
      );
      final calls = <String>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          expect(request.prefetch, isTrue);
          calls.add(episode.id);
          if (calls.length == 1) {
            throw 'RATE_LIMIT_COOLDOWN: retry in 1 seconds';
          }
          return media[episode.id] = _Media(episode.id);
        },
        canRun: () => true,
      );
      await select(app, 0);
      queue.update(50, 100);
      await drain();
      queue.update(80, 100);
      await drain();
      expect(calls, ['22222', '44444']);
      expect(queue.next?.index, 1);
      await Future<void>.delayed(const Duration(milliseconds: 1050));
      queue.update(81, 100);
      await drain();
      expect(calls, ['22222', '44444', '22222', '33333']);
      final ready = await select(app, 1);
      expect(ready, same(media['22222']));
      await ready!.close();
    },
  );

  test('a swipe primes a single block without changing autoplay', () async {
    final other = library.related;
    final target = (season: other, index: 0);
    final block = Completer<bool>();
    final ready = _Media('other1')..part = block;
    var lookups = 0;
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, request) async {
        lookups++;
        expect(request.warmup, isTrue);
        return ready;
      },
      canRun: () => available,
    );
    await select(series, 0);
    available = false;
    queue.update(1, 100, swipe: target);
    expect(lookups, 0);
    available = true;
    queue.update(2, 100, swipe: target);
    await drain();
    block.complete(false);
    await drain();
    queue.update(5, 100, swipe: target);
    await drain();
    expect(ready.targets, [10]);
    expect(lookups, 1);
    expect(queue.next, isNull);
    expect(await select(other, 0), same(ready));
    queue.cancel();
    expect(ready.closes, 0);
    await ready.close();
  });

  test('a second warmed premiere survives the first swipe', () async {
    final first = (_series('first', 1), 0);
    final second = (_series('second', 1), 0);
    void update({required bool secondary}) => queue.update(
      2,
      100,
      swipe: (season: first.$1, index: first.$2),
      followingSwipe: (season: second.$1, index: second.$2),
      allowFollowingSwipe: secondary,
      stageEpisodes: false,
    );
    update(secondary: false);
    await drain();
    update(secondary: false);
    expect(media.containsKey('second1'), isFalse);
    update(secondary: true);
    await drain();
    expect(queue.next, isNull);
    final secondMedia = media['second1']!;
    expect(secondMedia.targets, [10]);
    expect(await select(first.$1, first.$2), same(media['first1']));
    expect(await select(second.$1, second.$2), same(secondMedia));
    queue.cancel();
    expect(secondMedia.closes, 0);
    await secondMedia.close();
  });

  test(
    'rolling playback keeps just the previous and next three positions',
    () async {
      EpisodeChoice at(int index) => (season: series, index: index);
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          expect(request.warmup, isTrue);
          return media[episode.id] = _Retainable(episode.id);
        },
        canRun: () => available,
      );
      final playing = _Retainable('a2');
      await queue.select(at(1), {series.id}, 0, previous: at(0), next: at(2));
      void warmA() => queue.update(
        2,
        100,
        earlyEpisodes: [at(2), at(3), at(4)],
        warmPrevious: true,
      );
      warmA();
      await drain();
      warmA();
      await drain();
      expect(media.keys, unorderedEquals(['a1', 'a3', 'a4', 'a5']));
      expect(media.values.every((m) => m.targets.length == 1), isTrue);

      final third = await queue.select(
        at(2),
        {series.id},
        0,
        previous: at(1),
        next: at(3),
        departing: playing,
      );
      expect(third, same(media['a3']));
      expect(media['a1']!.closes, 1);
      expect(playing.detaches, 1);
      queue.update(
        2,
        100,
        earlyEpisodes: [at(3), at(4), at(5)],
        warmPrevious: true,
      );
      await drain();
      final rewind = await queue.select(
        at(1),
        {series.id},
        0,
        previous: at(0),
        next: at(2),
        departing: third! as RetainableMedia,
      );
      expect(rewind, same(playing));
      expect(media['a6']!.closes, 1);
      expect(
        await queue.select(
          at(2),
          {series.id},
          0,
          previous: at(1),
          next: at(3),
          departing: playing,
        ),
        same(third),
      );
      queue.cancel();
      expect(playing.closes, 1);
      expect(media['a4']!.closes, 1);
      expect(media['a5']!.closes, 1);
      expect(media['a3']!.closes, 0);
      await third.close();
    },
  );

  test('all three swipe premieres survive cursor shifts', () async {
    final a = (season: _series('p1', 1), index: 0);
    final b = (season: _series('p2', 1), index: 0);
    final c = (season: _series('p3', 1), index: 0);
    for (var i = 0; i < 3; i++) {
      queue.update(
        2,
        100,
        swipe: a,
        followingSwipe: b,
        thirdSwipe: c,
        stageEpisodes: false,
      );
      await drain();
    }
    expect(media.keys, ['p11', 'p21', 'p31']);
    for (final choice in [a, b, c]) {
      final hit = await queue.select(
        choice,
        const {},
        0,
        recommendations: true,
        waitForSource: Duration.zero,
      );
      expect(hit, same(media[choice.season.episodes.first.id]));
      await hit!.close();
    }
  });

  test(
    'lookahead pauses at one slot until foreground buffer recovers',
    () async {
      queue.update(51000, 100000, allowFollowingSwipe: false);
      await drain();
      expect(media.keys, ['a2']);
      queue.update(51000, 100000, allowFollowingSwipe: true);
      await drain();
      expect(media.keys, ['a2', 'a3', 'a4']);
    },
  );

  test(
    'a fast swipe releases an unfinished lookup at its own deadline',
    () async {
      final pending = Completer<BufferedMedia?>();
      final first = (season: library.related, index: 0);
      late PlaybackRequest request;
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (_, lookup) {
          request = lookup;
          return pending.future;
        },
        canRun: () => available,
      );
      await select(series, 0);
      queue.update(2, 100, swipe: first);
      expect(
        await queue.select(first, {}, 0, waitForSource: Duration.zero),
        isNull,
      );
      expect(request.active(), isFalse);
      final late = _Media('other1');
      pending.complete(late);
      await drain();
      expect(late.closes, 1);
    },
  );

  test(
    'leaving the intro retires the premiere and promotes the next episode',
    () async {
      queue.update(2, 100, swipe: (season: library.related, index: 0));
      await drain();
      final premiere = media['other1']!;
      queue.update(10, 100, swipe: (season: series, index: 1));
      await drain();
      expect(premiere.closes, 1);
      final next = media['a2']!;
      queue.update(50, 100);
      await drain();
      expect(next.targets, [10, 30]);
      expect(next.primes, [true, false]);
      expect(queue.next, (season: series, index: 1));
      expect(await select(series, 1), same(next));
      await next.close();
    },
  );

  test(
    'an in-flight warmup is reused at halfway and revoked on cancellation',
    () async {
      final pending = Completer<BufferedMedia?>();
      final requests = <PlaybackRequest>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) {
          requests.add(request);
          return pending.future;
        },
        canRun: () => true,
      );
      await select(series, 0);
      queue.update(5, 100, swipe: (season: series, index: 1));
      queue.update(50, 100);
      await drain();
      expect(requests, hasLength(1));
      expect(queue.next?.index, 1);
      queue.cancel();
      expect(requests.single.active(), isFalse);
      final late = _Media('a2');
      pending.complete(late);
      await drain();
      expect(late.closes, 1);
      expect(late.targets, isEmpty);
    },
  );

  test('a rejected warmup recovers at halfway without a retry loop', () async {
    final attempts = <bool>[];
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, request) async {
        if (episode.id == 'a2') attempts.add(request.warmup);
        if (request.warmup) throw const HttpException('unavailable');
        return media[episode.id] = _Media(episode.id);
      },
      canRun: () => true,
    );
    await select(series, 0);
    for (final position in [4, 10, 49]) {
      queue.update(position, 100, swipe: (season: series, index: 1));
      await drain();
    }
    expect(attempts, [true]);
    queue.update(51, 100);
    await drain();
    expect(attempts, [true, false]);
    final ready = media['a2']!;
    expect(ready.targets, [30]);
    expect(await select(series, 1), same(ready));
    await ready.close();
  });

  test(
    'a failed lookup spanning halfway still gets a staged attempt',
    () async {
      final warmup = Completer<BufferedMedia?>();
      final attempts = <bool>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          if (episode.id == 'a2') attempts.add(request.warmup);
          if (request.warmup) return warmup.future;
          return media[episode.id] = _Media(episode.id);
        },
        canRun: () => available,
      );
      await select(series, 0);
      queue.update(49, 100, swipe: (season: series, index: 1));
      queue.update(50, 100);
      await drain();
      expect(attempts, [true]);
      warmup.completeError(const HttpException('unavailable'));
      await drain();
      expect(attempts, [true, false]);
      expect(media['a2']!.targets, [30]);
      expect(media['a4']!.primes, [false]);
    },
  );

  test(
    'a second swipe revokes a lookup already claimed by the first swipe',
    () async {
      final pending = Completer<BufferedMedia?>();
      late PlaybackRequest first;
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          if (episode.id == 'a2') {
            first = request;
            return pending.future;
          }
          return media[episode.id] = _Media(episode.id);
        },
        canRun: () => true,
      );
      await select(series, 0);
      queue.update(5, 100, swipe: (season: series, index: 1));
      final superseded = select(series, 1);
      expect(first.active(), isTrue);
      await select(series, 2);
      expect(first.active(), isFalse);
      expect(
        await superseded.timeout(const Duration(milliseconds: 250)),
        isNull,
      );
      queue.update(5, 100, swipe: (season: series, index: 3));
      final late = _Media('a2');
      pending.complete(late);
      await drain();
      expect(late.closes, 1);
      expect(late.targets, isEmpty);
      final current = await select(series, 3);
      expect(current, same(media['a4']));
      await current!.close();
    },
  );

  test(
    'a fast advance primes the next resolved but untouched slot once',
    () async {
      final writing = Completer<bool>();
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, request) async {
          final item = media[episode.id] = _Media(episode.id);
          if (episode.id == 'a2') item.part = writing;
          return item;
        },
        canRun: () => true,
      );
      await select(series, 0);
      queue.update(50, 100);
      await drain();
      final third = media['a3']!;
      expect(third.targets, isEmpty);
      final claimed = await select(series, 1);
      writing.complete(false);
      queue.update(4, 100, swipe: (season: series, index: 2));
      await drain();
      queue.update(6, 100, swipe: (season: series, index: 2));
      expect(third.targets, [10]);
      expect(third.primes, [true]);
      expect(media['a4']!.targets, isEmpty);
      expect(await select(series, 2), same(third));
      await claimed!.close();
      await third.close();
    },
  );

  test(
    'two thresholds extend the same three sessions and slide on advance',
    () async {
      queue.update(800, 0);
      queue.update(49999, 100000);
      await drain();
      expect(media, isEmpty);
      queue.update(50000, 100000);
      await drain();
      queue.update(79999, 100000);
      await drain();
      expect(media.keys, ['a2', 'a3', 'a4']);
      expect(media.values.map((m) => m.targets), [
        [30],
        [20],
        [10],
      ]);
      queue.update(80000, 100000);
      await drain();
      queue.update(51000, 100000);
      queue.update(81000, 100000);
      await drain();
      expect(media.values.map((m) => m.targets), [
        [30, 50],
        [20, 40],
        [10, 30],
      ]);
      final claimed = await select(series, 1);
      expect(claimed, same(media['a2']));
      queue.update(50, 100);
      await drain();
      expect(media.values.map((m) => m.targets), [
        [30, 50],
        [20, 40],
        [10, 30],
        [10],
      ]);
      queue.cancel();
      expect(media.values.map((m) => m.closes), [0, 1, 1, 1]);
      await claimed!.close();
    },
  );

  test(
    'season and related title boundaries preserve the actual recommendation',
    () async {
      final first = _series('first', 1, season: 1);
      final second = _series('second', 1, season: 2);
      library.byId = {first.id: first, second.id: second};
      await select(first, 0);
      queue.update(80, 100);
      await drain();
      expect(media.keys, ['second1', 'other1', 'other2']);
      expect(library.recommendations, [
        ['first', 'second'],
      ]);
      expect(queue.next?.season, same(second));
      await (await select(second, 0))!.close();
      expect(queue.next?.season, same(library.related));
      queue.update(80, 100);
      await drain();
      expect(media['other1']!.targets, [40, 50]);
      expect(media['other2']!.targets, [30, 40]);
      expect(media['other3']!.targets, [30]);
      expect(library.recommendations, hasLength(1));
    },
  );

  test('manual skips transfer just the selected entry and drop mismatched qualities', () async {
    queue.update(80, 100);
    await drain();
    expect(await select(series, 2), same(media['a3']));
    expect(media['a2']!.closes, 1);
    expect(await select(series, 3, edge: 540), isNull);
    expect(media['a4']!.closes, 1);
    expect(queue.next, isNull);
  });

  test('a slow range does not block source preparation or concurrent priority changes', () async {
    final first = Completer<bool>();
    final third = Completer<BufferedMedia?>();
    final lookups = <String>[];
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, _) async {
        lookups.add(episode.id);
        if (episode.id == 'a4') return third.future;
        final result = media[episode.id] = _Media(episode.id);
        if (episode.id == 'a2') result.part = first;
        return result;
      },
      canRun: () => available,
    );
    await select(series, 0);
    queue.update(50, 100);
    await drain();
    expect(lookups, ['a2', 'a3', 'a4']);
    expect(media['a2']!.targets, [30]);
    expect(media['a3']!.targets, isEmpty);
    final second = media['a3']!.part = Completer<bool>();
    first.complete(true);
    await drain();
    expect(media['a3']!.targets, [20]);
    queue.update(80, 100);
    expect(media['a2']!.targets, [30]);
    second.complete(true);
    await drain();
    expect(media['a2']!.targets, [30, 50]);
    expect(media['a3']!.targets, [20, 40]);
    final last = _Media('a4');
    third.complete(last);
    await drain();
    expect(last.targets, [30]);
  });

  test(
    'suspension stops the next range, partial media can be claimed immediately',
    () async {
      final step = Completer<bool>();
      final partial = _Media('a2')..part = step;
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, _) async =>
            episode.id == 'a2' ? partial : _Media(episode.id),
        canRun: () => available,
      );
      await select(series, 0);
      queue.update(50, 100);
      await drain();
      available = false;
      step.complete(false);
      await drain();
      expect(partial.targets, [30]);
      available = true;
      partial.part = Completer<bool>();
      queue.update(80, 100);
      await drain();
      expect(await select(series, 1), same(partial));
      partial.part!.complete(false);
      await drain();
      expect(partial.targets, [30, 50]);
      expect(partial.closes, 0);
      await partial.close();
    },
  );

  test(
    'cancelled lookups release late sessions and never open a stale entry',
    () async {
      final lookup = Completer<BufferedMedia?>();
      final late = _Media('a2');
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (_, _) => lookup.future,
        canRun: () => true,
      );
      await select(series, 0);
      queue.update(80, 100);
      await drain();
      queue.cancel();
      lookup.complete(late);
      await drain();
      expect(late.closes, 1);
      expect(late.targets, isEmpty);
      expect(await select(series, 1), isNull);
    },
  );

  test('a preparation failure leaves the other two slots usable', () async {
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, _) async {
        if (episode.id == 'a2') throw const HttpException('unavailable');
        return media[episode.id] = _Media(episode.id);
      },
      canRun: () => true,
    );
    await select(series, 0);
    queue.update(80, 100);
    await drain();
    expect(await select(series, 1), isNull);
    expect(await select(series, 2), same(media['a3']));
    expect(media['a4']!.targets, [30]);
  });

  test(
    'the second stage retries failed lookups without reopening ready media',
    () async {
      final attempts = <String>[];
      queue = PlaybackPrefetch(
        resolve: library.followingEpisode,
        prepare: (episode, _) async {
          attempts.add(episode.id);
          if (attempts.length == 1) throw TimeoutException('offline');
          return media[episode.id] = _Media(episode.id);
        },
        canRun: () => available,
      );
      await select(series, 0);
      queue.update(50, 100);
      await drain();
      queue.update(79, 100);
      await drain();
      expect(attempts, ['a2', 'a3', 'a4']);
      queue.update(80, 100);
      await drain();
      expect(attempts, ['a2', 'a3', 'a4', 'a2']);
      expect(media['a2']!.targets, [50]);
      expect(media['a3']!.targets, [20, 40]);
      expect(media['a4']!.targets, [10, 30]);
      expect(await select(series, 1), same(media['a2']));
    },
  );

  test('a lookup that fails while paused waits for the next stage', () async {
    final lookup = Completer<BufferedMedia?>();
    final attempts = <String>[];
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, _) async {
        attempts.add(episode.id);
        if (attempts.length == 1) return lookup.future;
        return media[episode.id] = _Media(episode.id);
      },
      canRun: () => available,
    );
    await select(series, 0);
    queue.update(50, 100);
    await drain();
    expect(attempts, ['a2']);

    available = false;
    lookup.completeError(const HttpException('unavailable'));
    await drain();
    available = true;
    queue.update(60, 100);
    await drain();
    expect(attempts, ['a2', 'a3', 'a4']);
    expect(media['a2'], isNull);

    queue.update(80, 100);
    await drain();
    expect(attempts, ['a2', 'a3', 'a4', 'a2']);
    expect(media['a2']!.targets, [50]);
  });

  test('a stalled lookup cannot block or unlock a replacement queue', () async {
    final stale = Completer<BufferedMedia?>();
    final step = Completer<bool>();
    final next = _Media('a5')..part = step;
    queue = PlaybackPrefetch(
      resolve: library.followingEpisode,
      prepare: (episode, _) async => switch (episode.id) {
        'a2' => stale.future,
        'a5' => next,
        _ => _Media(episode.id),
      },
      canRun: () => true,
    );
    await select(series, 0);
    queue.update(50, 100);
    await drain();
    await select(series, 3);
    queue.update(50, 100);
    await drain();
    expect(next.targets, [30]);
    final old = _Media('a2');
    stale.complete(old);
    await drain();
    expect(old.closes, 1);
    queue.update(80, 100);
    await drain();
    expect(next.targets, [30]);
    step.complete(true);
    await drain();
    expect(next.targets, [30, 50]);
  });

  test('HLS cold start reuses the validated manifest and streams only requested segments', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    final requests = <String>[];
    origin.listen((request) async {
      requests.add(request.uri.path);
      request.response.add([0x47, ...List.filled(187, 1)]);
      await request.response.close();
    });
    final base = Uri.parse('http://127.0.0.1:${origin.port}/');
    final stream = await BufferedPlaylist.stream((
      uri: base.resolve('original.m3u8'),
      proxy: 'DIRECT',
      segments: [
        for (final part in ['first', 'second'])
          PublisherSegment(
            url: base.resolve('$part.ts').toString(),
            seconds: 5,
          ),
      ],
    ));
    final url = Uri.parse(stream.url);
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    try {
      final manifest = await (await client.getUrl(url)).close();
      final text = await utf8.decoder.bind(manifest).join();
      expect(text, contains('#EXTINF:5.000000,\n1.ts'));
      expect(text, isNot(contains(base.toString())));
      expect(requests, isEmpty);
      final segment = await (await client.getUrl(url.resolve('1.ts'))).close();
      expect(await segment.fold<int>(0, (n, bytes) => n + bytes.length), 188);
      expect(requests, ['/second.ts']);
    } finally {
      await stream.close();
    }
    await expectLater(
      Socket.connect(url.host, url.port),
      throwsA(isA<SocketException>()),
    );
  });

  test(
    'HLS warmup rejects a segment over 4 MiB without blocking staged buffering',
    () async {
      final root = await Directory.systemTemp.createTemp('sableen-prime-');
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const length = ((4 << 20) ~/ 188 + 1) * 188;
      var requests = 0;
      server.listen((request) async {
        requests++;
        final bytes = Uint8List(length);
        for (var at = 0; at < length; at += 188) {
          bytes[at] = 0x47;
        }
        request.response.contentLength = length;
        request.response.add(bytes);
        try {
          await request.response.close();
        } on SocketException {
          // The warmup closes immediately after checking Content-Length.
        }
      });
      final base = Uri.parse('http://127.0.0.1:${server.port}/');
      final cached = await BufferedPlaylist.open(
        (
          uri: base,
          proxy: 'DIRECT',
          segments: [
            PublisherSegment(url: base.resolve('0.ts').toString(), seconds: 10),
          ],
        ),
        root,
        8 << 20,
      );
      addTearDown(cached.close);
      final files = root.list(recursive: true).where((f) => f is File);
      expect(await cached.fill(10, warmup: true), isFalse);
      expect(await files.isEmpty, isTrue);
      expect(await cached.fill(10), isTrue);
      expect(requests, 2);
      expect(
        (await root.list(recursive: true).where((f) => f is File).single)
            .statSync()
            .size,
        length,
      );
    },
  );

  test(
    'an oversized HLS segment is discarded and remains playable online',
    () async {
      final root = await Directory.systemTemp.createTemp('sableen-hls-cap-');
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.contentLength = 376;
        request.response.add(List.filled(376, 0x47));
        await request.response.close();
      });
      final base = Uri.parse('http://127.0.0.1:${server.port}/');
      final cached = await BufferedPlaylist.open(
        (
          uri: base,
          proxy: 'DIRECT',
          segments: [
            PublisherSegment(url: base.resolve('0.ts').toString(), seconds: 10),
          ],
        ),
        root,
        188,
      );
      addTearDown(cached.close);
      expect(await cached.fill(30), isTrue);
      expect(await cached.fill(50), isTrue);
      expect(requests, 1);
      expect(
        await root.list(recursive: true).where((f) => f is File).isEmpty,
        isTrue,
      );
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        Uri.parse(cached.url).resolve('0.ts'),
      );
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      expect(
        await response.fold<int>(0, (size, bytes) => size + bytes.length),
        376,
      );
      expect(requests, 2);
    },
  );

  test('HLS uses timed segment boundaries and serves saved bytes without redownloading', () async {
    final root = await Directory.systemTemp.createTemp('sableen-hls-test-');
    addTearDown(() => root.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <int>[];
    server.listen((request) async {
      final index = int.parse(request.uri.pathSegments.single);
      requests.add(index);
      request.response.add([0x47, ...List.filled(187, index)]);
      await request.response.close();
    });
    final base = Uri.parse('http://127.0.0.1:${server.port}/');
    final segments = [
      for (final (i, seconds) in [3.0, 4.0, 3.0, 10.0].indexed)
        PublisherSegment(url: base.resolve('$i').toString(), seconds: seconds),
    ];
    final cached = await BufferedPlaylist.open(
      (uri: base, proxy: 'DIRECT', segments: segments),
      root,
      188 * 4,
    );
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => client.close(force: true));
    Future<List<int>> read(String path) async {
      final request = await client.getUrl(Uri.parse(cached.url).resolve(path));
      final response = await request.close();
      expect(response.statusCode, 200);
      return response.fold<List<int>>([], (data, bytes) => data..addAll(bytes));
    }

    try {
      expect(await cached.fill(30), isFalse);
      expect(await cached.fill(30), isTrue);
      expect(requests, [0, 1]);
      final extending = cached.fill(50);
      final playback = read('2.ts');
      expect(await extending, isTrue);
      expect((await playback).last, 2);
      expect(requests, [0, 1, 2]);
      final manifest = utf8.decode(await read('index.m3u8'));
      expect(manifest, contains('#EXTINF:4.000000,\n1.ts'));
      expect(manifest, isNot(contains(base.toString())));
      for (final path in ['0.ts?url=1', '../0.ts', '0.ts']) {
        final request = await client.getUrl(
          Uri.parse(cached.url).resolve(path),
        );
        if (path == '0.ts') request.headers.host = 'example.org';
        final response = await request.close();
        expect(response.statusCode, HttpStatus.notFound);
        await response.drain<void>();
      }
      expect((await read('1.ts')).last, 1);
      expect((await read('2.ts')).last, 2);
      expect(requests, [0, 1, 2]);
      expect((await read('3.ts')).last, 3);
      expect(requests, [0, 1, 2, 3]);
    } finally {
      await cached.close();
    }
    expect(await root.list().isEmpty, isTrue);
  });
}
