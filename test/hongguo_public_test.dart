import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/episode_media.dart';
import 'package:sableen/hongguo_public.dart';
import 'package:sableen/playback_source.dart';
import 'package:sableen/src/rust/api/library.dart';

const _first = 'v1_first_video';
const _second = 'v1_second_video';
const _base = 'https://hongguoduanju.com/player/12345';
const _drama = Drama(
  id: '12345',
  title: '测试',
  tags: [],
  publishedIds: ['23456', '34567', '45678'],
  episodes: [
    Episode(id: '23456', title: '第1集', url: ''),
    Episode(id: '34567', title: '第2集', url: ''),
    Episode(id: '45678', title: '第3集', url: ''),
  ],
);

String _html({
  String vid = _first,
  int number = 1,
  bool available = true,
  bool standalone = false,
  bool grouped = false,
}) {
  final state = {
    'loaderData': {
      'player': {
        'isSuccess': true,
        'series_id': _drama.id,
        'vid': vid,
        'seriesDetail': {'series_id': _drama.id, 'episode_cnt': 73},
        'accessibleEpisodeTargets': {_first: '23456', _second: '34567'},
        'publicVideoSeo': {
          'seriesId': _drama.id,
          'itemId': vid,
          'available': available,
          'durationSeconds': 91.532,
        },
        if (!standalone)
          'episodeSummaries': [
            {'item_id': vid, 'episode_no': number, 'duration_seconds': 90},
          ],
      },
    },
  };
  final page = '$_base/$vid';
  const group = {'@id': 'https://hongguoduanju.com/#series-group-123456'};
  final metadata = {
    '@graph': [
      if (grouped)
        {
          '@type': 'TVSeason',
          '@id': '${_drama.hongguoDetails}#season',
          'partOfSeries': group,
        },
      {
        '@type': 'TVEpisode',
        'url': page,
        '@id': '$page#episode',
        'episodeNumber': number,
        if (standalone)
          'partOfSeries': {'@id': '${_drama.hongguoDetails}#series'}
        else
          'partOfSeason': {'@id': '${_drama.hongguoDetails}#season'},
        if (grouped) 'partOfSeries': group,
        'video': {'@id': '$page#video'},
      },
      {
        '@type': 'VideoObject',
        'url': page,
        '@id': '$page#video',
        'about': {'@id': '$page#episode'},
        'contentUrl': 'https://hongguoduanju.com/video/public/$vid/360p.mp4',
      },
    ],
  };
  return '<script type="application/ld+json">${jsonEncode(metadata)}</script>'
      '<script>_ROUTER_DATA = ${jsonEncode(state)};\n</script>';
}

Future<String> _route(Uri uri) async => 'DIRECT';

String _websiteOnly() {
  const page = '$_base/$_second';
  final graph = {
    '@graph': [
      {'@type': 'WebPage', '@id': '$page#webpage', 'url': page},
      {
        '@type': 'BreadcrumbList',
        'itemListElement': [
          {
            '@type': 'ListItem',
            'position': 1,
            'item': 'https://hongguoduanju.com',
          },
          {
            '@type': 'ListItem',
            'position': 2,
            'item': '${_drama.hongguoDetails}',
          },
          {'@type': 'ListItem', 'position': 3, 'item': page, 'name': '第2集'},
        ],
      },
    ],
  };
  final html = _html(vid: _second, number: 2);
  return '<script type="application/ld+json">${jsonEncode(graph)}</script>'
      '${html.substring(html.indexOf('<script>')).replaceFirst('publicVideoSeo', 'other')}';
}

PlaybackRequest _request(int index) => PlaybackRequest(
  () => true,
  publication: _drama.publicationOf(_drama.episodes[index]),
);

void main() {
  test('episode pages validate even the bindings they discard', () async {
    final episode = _html(vid: _second, number: 2);
    for (final invalid in [
      episode.replaceFirst('"23456"', '"34567"'),
      episode.replaceFirst('"$_first"', '"bad-alias"'),
      episode.replaceFirst('"23456"', '"invalid"'),
    ]) {
      final pages = HongguoPublicPages(
        read: (uri, _) async => uri.toString() == _base ? _html() : invalid,
      );
      expect(await pages.find('34567', _request(1), _route), isNull);
      expect(
        (await pages.find('23456', _request(0), _route))?.publicVideo,
        isTrue,
      );
    }
  });

  test(
    'a verified website-only link is never supplied as a media address',
    () async {
      final opened = <Uri>[];
      final pages = HongguoPublicPages(
        read: (uri, _) async =>
            uri.toString() == _base ? _html() : _websiteOnly(),
      );
      for (final prefetch in [true, false]) {
        final request = PlaybackRequest(
          () => true,
          prefetch: prefetch,
          publication: _drama.publicationOf(_drama.episodes[1]),
          onEpisodePage: opened.add,
        );
        expect(await pages.find('34567', request, _route), isNull);
        if (prefetch) expect(opened, isEmpty);
      }
      expect(opened.single.toString(), '$_base/$_second');
    },
  );

  test(
    'unverified website links cannot switch episode, series, or domain',
    () async {
      final html = _websiteOnly();
      final links = <Uri>[];
      final request = PlaybackRequest(
        () => true,
        publication: _drama.publicationOf(_drama.episodes[1]),
        onEpisodePage: links.add,
      );
      for (final bad in [
        html.replaceFirst('第2集', '第3集'),
        html.replaceFirst('"episode_no":2', '"episode_no":1'),
        html.replaceFirst('series_id=12345', 'series_id=22345'),
        html.replaceFirst('$_second#webpage', '$_first#webpage'),
        html.replaceFirst('"item":"$_base', '"item":"https://example.org'),
        html.replaceFirst('"34567"', '"45678"'),
      ]) {
        final pages = HongguoPublicPages(
          read: (uri, _) async => uri.toString() == _base ? _html() : bad,
        );
        expect(await pages.find('34567', request, _route), isNull);
      }
      expect(links, isEmpty);
    },
  );

  test('a season and its video must refer to the same series group', () async {
    final html = _html(grouped: true);
    final pages = HongguoPublicPages(read: (_, _) async => html);
    expect(
      (await pages.find('23456', _request(0), _route))?.publicVideo,
      isTrue,
    );
    final mismatched = HongguoPublicPages(
      read: (_, _) async => html.replaceFirst('group-123456', 'group-234567'),
    );
    expect(await mismatched.find('23456', _request(0), _route), isNull);
  });

  test('a timed out warmup does not hide a recovered website', () async {
    var calls = 0;
    final pages = HongguoPublicPages(
      read: (_, _) async {
        if (++calls == 1) throw TimeoutException('network lost');
        return _html();
      },
    );
    final failed = await Future.wait([
      pages.find('23456', _request(0), _route),
      pages.find('23456', _request(0), _route),
    ]);
    expect(failed, [null, null]);
    expect(
      (await pages.find('23456', _request(0), _route))?.publicVideo,
      isTrue,
    );
    expect(calls, 2);
  });

  test(
    'a stale network failure cannot evict a newer page after cleanup',
    () async {
      final pending = Completer<String>();
      var calls = 0;
      final pages = HongguoPublicPages(
        read: (_, _) async => ++calls == 1 ? pending.future : _html(),
      );
      final old = pages.find('23456', _request(0), _route);
      await Future<void>.delayed(Duration.zero);
      pages.clear();
      final current = await pages.find('23456', _request(0), _route);
      pending.completeError(TimeoutException('old request'));
      expect(await old, isNull);
      expect(await pages.find('23456', _request(0), _route), same(current));
      expect(calls, 2);
    },
  );

  test('a refused website lookup is not immediately repeated', () async {
    var calls = 0;
    final pages = HongguoPublicPages(
      read: (_, _) async {
        calls++;
        throw const FormatException('Publisher refused the request');
      },
    );
    expect(await pages.find('23456', _request(0), _route), isNull);
    expect(await pages.find('23456', _request(0), _route), isNull);
    expect(calls, 1);
  });

  test('a standalone public premiere cannot replace missing later episodes or mark the end of a season', () async {
    const title = Drama(id: '12345', title: '测试', tags: [], episodes: []);
    final pages = HongguoPublicPages(
      read: (_, _) async => _html(standalone: true),
    );
    final first = await pages.premiere(title, _route);
    expect(first?.episodes.single.id, '23456');
    expect(first?.episodeCount, 73);
    expect(first?.endsSeasonAt(0), isFalse);
    expect(await pages.premiere(title, _route, resumeId: '34567'), isNull);
    expect(await pages.premiere(_drama, _route), isNull);
    final source = await pages.find('23456', _request(0), _route);
    expect(source?.publishedMs, 91532);
    expect(source?.publicVideo, isTrue);
  });

  test(
    'website page and release order are specific to the requested series',
    () {
      expect(
        _drama.hongguoDetails.toString(),
        'https://hongguoduanju.com/detail?series_id=12345',
      );
      const invalid = Drama(
        id: '12345&next=https://example.org',
        title: '',
        tags: [],
        episodes: [],
      );
      expect(invalid.hongguoDetails, isNull);
      expect(invalid.publicationOf(_drama.episodes.first), isNull);
      expect(
        _drama.publicationOf(const Episode(id: '45679', title: '', url: '')),
        isNull,
      );
    },
  );

  test('concurrent requests share only the public page, never a video across episodes', () async {
    final calls = <Uri>[];
    final pages = HongguoPublicPages(
      read: (uri, route) async {
        calls.add(uri);
        expect(route, 'DIRECT');
        return uri.toString() == _base
            ? _html()
            : _html(vid: _second, number: 2);
      },
    );
    final sources = await Future.wait([
      for (final (i, file) in _drama.episodes.indexed)
        pages.find(file.id, _request(i), _route),
    ]);
    expect(calls.map((u) => u.toString()), [_base, '$_base/$_second']);
    expect(
      sources.first?.url,
      'https://hongguoduanju.com/video/public/$_first/360p.mp4',
    );
    expect(sources.first?.publicVideo, isTrue);
    expect(sources.first?.publishedMs, 90000);
    expect(
      sources[1]?.url,
      'https://hongguoduanju.com/video/public/$_second/360p.mp4',
    );
    expect(sources.last, isNull);
    pages.clear();
    await pages.find('23456', _request(0), _route);
    expect(calls, hasLength(3));
  });

  test(
    'a redirected, missing or mismatched episode never plays the premiere',
    () async {
      for (final html in [
        _html(),
        _html(vid: _second, number: 2, available: false),
        _html(vid: _second, number: 3),
        '<script>invalid</script>',
      ]) {
        final pages = HongguoPublicPages(
          read: (uri, _) async => uri.toString() == _base ? _html() : html,
        );
        expect(await pages.find('34567', _request(1), _route), isNull);
      }
    },
  );

  test(
    'requires matching identity, public metadata, address and linked JSON-LD',
    () async {
      for (final html in [
        _html(available: false),
        _html().replaceFirst('"series_id":"12345"', '"series_id":"54321"'),
        _html().replaceFirst(
          '"seriesDetail":{"series_id":"12345"',
          '"seriesDetail":{"series_id":"54321"',
        ),
        _html().replaceFirst('"episode_cnt":73', '"episode_cnt":1'),
        _html().replaceFirst(
          '"partOfSeason":',
          '"partOfSeries":{"@id":"wrong"},"partOfSeason":',
        ),
        _html().replaceFirst('"23456"', '"34567"'),
        _html().replaceFirst('"episodeNumber":1', '"episodeNumber":2'),
        _html().replaceFirst(
          'series_id=12345#season',
          'series_id=54321#season',
        ),
        _html().replaceFirst('"contentUrl"', '"privateUrl"'),
        _html().replaceFirst('hongguoduanju.com/video', 'example.org/video'),
        _html().replaceFirst('/$_first/360p.mp4', '/$_second/360p.mp4'),
        _html().replaceFirst('360p.mp4', '360p.mp4?token=abc'),
        _html().replaceFirst('"about"', '"unknown"'),
        _html().replaceFirst('"loaderData":', 'malformed'),
      ]) {
        final pages = HongguoPublicPages(read: (_, _) async => html);
        expect(await pages.find('23456', _request(0), _route), isNull);
      }
    },
  );

  test(
    'exact switches and cancelled requests do not start a second lookup',
    () async {
      var active = true;
      final loaded = Completer<String>();
      var reads = 0;
      final pages = HongguoPublicPages(
        read: (_, _) async {
          reads++;
          return loaded.future;
        },
      );
      final target = _drama.publicationOf(_drama.episodes[1]);
      final exact = PlaybackRequest(
        () => active,
        exact: true,
        publication: target,
      );
      expect(await pages.find('34567', exact, _route), isNull);
      expect(reads, 0);
      final pending = pages.find(
        '34567',
        PlaybackRequest(() => active, publication: target),
        _route,
      );
      await Future<void>.delayed(Duration.zero);
      active = false;
      loaded.complete(_html());
      await expectLater(pending, throwsStateError);
      expect(reads, 1);
    },
  );
}
