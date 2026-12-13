import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
  int closes = 0;
  Completer<bool>? part;

  @override
  Future<bool> fill(int percent) async {
    targets.add(percent);
    return part?.future ?? true;
  }

  @override
  Future<void> close() async {
    closes++;
  }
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
