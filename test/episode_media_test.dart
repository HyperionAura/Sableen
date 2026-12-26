import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/episode_media.dart';
import 'package:sableen/episode_picker.dart';
import 'package:sableen/player_sheet.dart';
import 'package:sableen/src/rust/api/library.dart';

void main() {
  test(
    'large published seasons retain files and a bounded on-demand window',
    () {
      final ids = List.generate(20000, (i) => '${100000 + i}');
      final drama = Drama(
        id: '456789',
        title: '长篇',
        tags: const [],
        publishedIds: ids,
        episodes: [
          Episode(
            id: ids[128],
            title: '正片',
            url: 'https://media.example/128',
            listedMs: 50000,
            durationMs: 50000,
            sha256: 'fixture',
            bytes: 1000,
          ),
        ],
      ).forPlayback({}, hongguoSeries: true);
      expect(drama.episodes.length, ids.length);
      expect(drama.catalogFiles.single.id, ids[128]);
      expect(drama.coverage, (
        full: 1,
        demand: 19999,
        previewMs: null,
        hasMedia: true,
      ));
      final first = drama.episodes[0];
      expect(drama.nextEpisodeIndex(19998), 19999);
      expect(drama.previousEpisodeIndex(19999), 19998);
      expect(drama.episodes[0], same(first));
      for (var i = 0; i < ids.length; i++) {
        if (drama.episodes[i].id != ids[i]) fail('Wrong episode at $i');
      }
      expect(drama.episodes[0], isNot(same(first)));
      expect(drama.episodes[0].title, '第1集');
      expect(drama.episodes[128], same(drama.catalogFiles.single));
      expect(drama.episodes.last.title, '第20000集');
      expect(drama.publicationOf(drama.episodes.last, hint: 1)?.number, 20000);
      expect(drama.publicationOf(drama.episodes[1], hint: 1)?.number, 2);
      expect(drama.episodes.clear, throwsUnsupportedError);
    },
  );

  test(
    'history and release order stay independent when some files are missing',
    () {
      const drama = Drama(
        id: '12345',
        title: '分集',
        tags: [],
        publishedIds: ['1001', '1002', '1003', '1004'],
        episodes: [
          Episode(id: '1001', title: '甲', url: ''),
          Episode(id: '1003', title: '丙', url: ''),
          Episode(id: '1004', title: '丁', url: ''),
        ],
      );
      Progress saved(String id, int at) => Progress(
        drama: drama.id,
        episode: id,
        positionMs: at,
        watchedMs: at,
        durationMs: 50000,
        updated: at,
        completed: false,
      );
      final latest = saved('1004', 3000);
      expect(
        drama.latestPlayable([
          saved('1002', 4000),
          latest,
          saved('1004', 2500),
          saved('1001', 1000),
        ]),
        same(latest),
      );
      expect(drama.latestPlayable([saved('1002', 1000)]), isNull);
      expect(drama.releaseIndex(1), 2);
      expect(drama.publicationOf(drama.episodes[1], hint: 1)?.number, 3);
      expect(drama.previousEpisodeIndex(1), isNull);
      expect(drama.nextEpisodeIndex(0), isNull);
      expect(drama.nextEpisodeIndex(1), 2);
      expect(drama.selectableIndex('1002', hint: 1), isNull);
      expect(drama.selectableIndex('1003', hint: 2), 1);
    },
  );

  test('Published IDs alone cannot create playable sources', () {
    const drama = Drama(
      id: '100',
      title: '整季',
      tags: [],
      publishedIds: ['1000', '2000'],
      episodeCount: 2,
      episodes: [],
    );
    final catalog = drama.forPlayback(const {});
    expect(catalog.publishedIds, drama.publishedIds);
    expect(catalog.episodes, isEmpty);
    expect(catalog.startingIndex(selectedId: '2000'), isNull);
  });

  test('The Hongguo public URL can serve a different cut than the catalog', () {
    const official = Episode(
      id: '1000',
      title: '第1集',
      url: 'https://hongguoduanju.com/video/public/v1_test_video/360p.mp4',
      page: 'https://hongguoduanju.com/player/100',
      durationMs: 10000,
      listedMs: 120000,
      bytes: 1000,
      sha256: 'fixture',
    );
    expect(official.hasHongguoPublicVideo, isTrue);
    expect(official.isPublishedCut(10500), isFalse);
    expect(official.isPublishedCut(114999), isFalse);
    expect(official.isPublishedCut(118000), isTrue);
    expect(official.isPublishedCut(122000), isTrue);
    final otherHost = official.withEncoding(
      const VideoEncoding(
        width: 360,
        height: 640,
        bytes: 1000,
        sha256: 'fixture',
        url: 'https://hongguoduanju.com.example/video/public/v1_test_video/360p.mp4',
      ),
    );
    expect(otherHost.hasHongguoPublicVideo, isFalse);
  });

  test('Hongguo catalogs expose every published episode to the app player', () {
    const drama = Drama(
      id: '100',
      title: '整季',
      tags: [],
      publishedIds: [
        '7706514645208534041',
        '7706514815799282713',
        '7706514786745338905',
      ],
      episodeCount: 3,
      episodes: [
        Episode(
          id: '7706514645208534041',
          title: '第1集 · 10 秒片段',
          url: 'https://hongguoduanju.com/video/public/v1_test/360p.mp4',
          page: 'https://hongguoduanju.com/player/100',
          durationMs: 10000,
          listedMs: 178000,
          bytes: 1,
          sha256: '0000000000000000000000000000000000000000000000000000000000000001',
        ),
      ],
    );
    final expanded = drama.forPlayback(const {}, supportsCenc: true);
    expect(expanded.episodes, hasLength(3));
    expect(expanded.episodes[0].title, '第1集');
    expect(expanded.episodes[0].playsHongguoApp, isTrue);
    expect(expanded.episodes[0].needsHongguoAppStream, isTrue);
    expect(expanded.episodes[1].url, isEmpty);
    expect(expanded.episodes[1].playsHongguoApp, isTrue);
    expect(expanded.episodes[1].needsHongguoAppStream, isTrue);
    const verified = Episode(
      id: '7706514645208534041',
      title: '第1集',
      url: 'https://cdn.example/full.mp4',
      page: 'https://hongguoduanju.com/player/100',
      durationMs: 178000,
      listedMs: 178000,
      bytes: 1,
      sha256:
          '0000000000000000000000000000000000000000000000000000000000000002',
    );
    expect(verified.playsHongguoApp, isTrue);
    expect(verified.needsHongguoAppStream, isFalse);
    expect(expanded.startingIndex(), 0);
    expect(expanded.startingIndex(selectedId: '7706514786745338905'), 2);
    expect(expanded.nextEpisodeIndex(0), 1);
    expect(expanded.previousEpisodeIndex(2), 1);
    expect(expanded.fullEpisodes, isEmpty);
    expect(expanded.onDemandCount, 3);
    Progress history(int duration) => Progress(
      drama: drama.id,
      episode: expanded.episodes.first.id,
      durationMs: duration,
      positionMs: duration,
      watchedMs: duration,
      completed: true,
      updated: 1,
    );
    final preview = expanded.episodes.first;
    expect(preview.replacesShorterCut(history(10000)), isTrue);
    expect(
      preview.replacesShorterCut(history(10000), localFile: true),
      isFalse,
    );
    expect(preview.hasLongerHistory(history(178000), localFile: true), isTrue);
    expect(preview.hasLongerHistory(history(178000)), isFalse);
  });

  test('Hongguo catalogs synthesize every missing episode for the app', () {
    const drama = Drama(
      id: '7706110640078736408',
      title: '只有发布顺序',
      tags: [],
      episodeCount: 3,
      publishedIds: [
        '7706112726304558105',
        '7706112723335007257',
        '7706112299437657113',
      ],
      episodes: [],
    );
    final expanded = drama.forPlayback(
      const {},
      supportsCenc: true,
      hongguoSeries: true,
    );
    expect(expanded.episodes, hasLength(3));
    expect(expanded.episodes.every((e) => e.url.isEmpty), isTrue);
    expect(expanded.episodes.every((e) => e.needsHongguoAppStream), isTrue);
    expect(expanded.onDemandCount, 3);
    expect(expanded.fullEpisodes, isEmpty);
  });

  testWidgets('The episode picker never opens a browser', (tester) async {
    const drama = Drama(
      id: '100',
      title: '游客剧集',
      tags: [],
      publishedIds: ['1', '2', '3'],
      episodes: [
        Episode(
          id: '1',
          title: '第1集',
          url: 'https://example.org/preview.mp4',
          page: 'https://hongguoduanju.com/player/100',
          durationMs: 10000,
          listedMs: 120000,
          bytes: 1000,
          sha256: 'preview',
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: EpisodePicker(drama: drama)),
      ),
    );
    expect(find.text('播放片段'), findsNothing);
    expect(find.textContaining('按需播放 1 集'), findsOneWidget);
    expect(find.byTooltip('官网观看'), findsNothing);
    expect(find.text('官网观看'), findsNothing);
    final second = tester.widget<ListTile>(
      find.widgetWithText(ListTile, '第2集'),
    );
    expect(second.enabled, isFalse);
    expect(second.onTap, isNull);
    expect(find.text('本集暂不可播'), findsWidgets);
    final third = tester.widget<ListTile>(find.widgetWithText(ListTile, '第3集'));
    expect(third.enabled, isFalse);
    expect(third.onTap, isNull);
  });

  testWidgets('The episode picker copies the selected title as text', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    const drama = Drama(id: '100', title: '可复制剧名', tags: [], episodes: []);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: EpisodePicker(drama: drama)),
      ),
    );
    await tester.tap(find.byTooltip('复制剧名'));
    await tester.pumpAndSettle();
    expect(copied, drama.title);
    expect(find.text('已复制剧名'), findsOneWidget);
  });

  testWidgets(
    'Measured full episodes replace the preview in the native episode picker',
    (tester) async {
      final ids = List.generate(96, (i) => '${i + 1}');
      final drama = Drama(
        id: '7706512650816982040',
        title: '少夫人来自东北3',
        tags: [],
        episodeCount: 96,
        publishedIds: ids,
        episodes: const [
          Episode(
            id: '1',
            title: '第1集 · 10 秒片段',
            url: 'https://example.org/preview.mp4',
            page: 'https://example.org/player',
            bytes: 1000,
            sha256: 'preview',
            durationMs: 10000,
            listedMs: 178000,
          ),
        ],
      );
      final season = drama.forPlayback(
        {},
        supplemental: const [
          Episode(
            id: '1',
            title: '第1集',
            url: 'https://example.org/episode-1',
            durationMs: 179680,
            listedMs: 179000,
            bytes: 2000,
            sha256: 'full',
          ),
        ],
      );
      expect(season.fullEpisodes.single.durationMs, 179680);
      EpisodeChoice? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showPlayerSheet<EpisodeChoice>(
                    context: context,
                    rotated: false,
                    builder: (_) => EpisodePicker(drama: season),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第1集'));
      await tester.pumpAndSettle();
      expect(result, (season: season, index: 0));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets('Edition switch uses the selected publisher’s episode list', (
    tester,
  ) async {
    Drama edition(String id, int count) => Drama(
      id: id,
      title: '同一部剧',
      tags: const [],
      episodeCount: count,
      publishedIds: List.generate(count, (i) => '$id-${i + 1}'),
      episodes: const [],
    );
    final original = edition('original', 102);
    final flick = edition('flick', 103);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpisodePicker(
            drama: flick,
            editionsFor: (_) => [original, flick],
          ),
        ),
      ),
    );
    expect(find.text('全 103 集'), findsOneWidget);
    await tester.tap(find.text('红果 102 集'));
    await tester.pumpAndSettle();
    expect(find.text('全 102 集'), findsOneWidget);
    await tester.tap(find.text('1–15'));
    await tester.pumpAndSettle();
    expect(find.text('91–102'), findsOneWidget);
    await tester.tap(find.text('FlickReels 103 集'));
    await tester.pumpAndSettle();
    expect(find.text('全 103 集'), findsOneWidget);
    expect(find.text('第1集'), findsOneWidget);
  });
  testWidgets(
    'Season switching preserves published gaps on mobile and desktop',
    (tester) async {
      Episode file(int episode) => Episode(
        id: '$episode',
        title: '第$episode集',
        url: 'https://example.org/$episode.mp4',
        durationMs: 120000,
        listedMs: 120000,
        bytes: 1000,
        sha256: 'a' * 64,
      );
      Drama season(int n, List<Episode> episodes) => Drama(
        id: 's$n',
        title: '剧集$n',
        tags: const [],
        seriesGroup: '99',
        seasonNumber: n,
        episodeCount: 2,
        publishedIds: const ['1', '2'],
        episodes: episodes,
      ).forPlayback({});
      final first = season(1, [file(1), file(2)]);
      final second = season(2, [file(2)]);
      final third = season(3, [file(1)]);
      expect(first.adjacentSeasonEpisode(second, 1), isNull);
      expect(first.adjacentSeasonEpisode(third, 1), isNull);
      expect(second.adjacentSeasonEpisode(first, -1), 1);
      expect(second.adjacentSeasonEpisode(third, 1), 0);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      for (final width in [390.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 740);
        EpisodeChoice? choice;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(width),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    choice = await showPlayerSheet<EpisodeChoice>(
                      context: context,
                      rotated: false,
                      sidePanel: true,
                      builder: (_) => EpisodePicker(
                        drama: first,
                        current: 1,
                        seasons: [first, second],
                        selectSeasonFirst: true,
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(
          find.byType(width >= 900 ? Dialog : BottomSheet),
          findsOneWidget,
        );
        if (width >= 900) {
          expect(
            tester.getRect(find.byType(EpisodePicker)).left,
            greaterThan(width / 2),
          );
        }
        await tester.tap(find.text('第 2 季 · 剧集2'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<ListTile>(find.widgetWithText(ListTile, '第1集')).enabled,
          isFalse,
        );
        await tester.tap(find.text('第2集'));
        await tester.pumpAndSettle();
        expect(choice?.season.id, second.id);
        expect(choice?.index, second.episodes.indexWhere((e) => e.id == '2'));
      }
    },
  );

  test(
    'A full episode is preferred to previews and replaces old preview progress',
    () {
      final show = Drama(
        id: 'show',
        title: 'Series',
        tags: const [],
        episodes: [
          for (final (id, time) in [('1', 10000), ('2', 171000), ('3', 171000)])
            Episode(
              id: id,
              title: id,
              url: 'https://example.org/$id.mp4',
              durationMs: time,
              listedMs: 171000,
            ),
        ],
      );
      Progress history(int duration) => Progress(
        drama: 'show',
        episode: '2',
        positionMs: duration,
        durationMs: duration,
        watchedMs: duration,
        updated: 0,
        completed: true,
      );
      expect(show.startingIndex(), 1);
      expect(show.startingIndex(selectedId: '1'), isNull);
      expect(show.startingIndex(last: history(10000)), 1);
      expect(show.episodes[1].replacesShorterCut(history(10000)), isTrue);
      expect(show.startingIndex(last: history(171000)), 2);
      expect(show.startingIndex(selectedId: '2', last: history(171000)), 1);
      expect(show.nextEpisodeIndex(1), 2);
      expect(show.previousEpisodeIndex(2), 1);
      expect(show.previousEpisodeIndex(1), isNull);
      expect(show.endsSeasonAt(1), isFalse);
      expect(show.endsSeasonAt(2), isTrue);
    },
  );
  test(
    'The guest catalog retains published gaps and excludes unverified media',
    () {
      Episode file(
        String id,
        int? measured,
        int? listed, {
        bool fingerprinted = true,
      }) => Episode(
        id: id,
        title: id,
        url: 'https://example.org/$id.mp4',
        durationMs: measured,
        page: 'https://example.org/player/$id',
        listedMs: listed,
        bytes: fingerprinted ? 1000 : null,
        sha256: fingerprinted ? 'a' * 64 : null,
      );
      final show = Drama(
        id: 'show',
        title: 'Series',
        tags: [],
        episodeCount: 5,
        publishedIds: ['1', '2', '3', '4', '5'],
        episodes: [
          file('4', 90000, 90000),
          file('1', 10000, 178000),
          file('3', 123000, null),
          file('2', 120000, 120000),
          file('5', 90000, 90000, fingerprinted: false),
        ],
      ).forPlayback({});
      expect(show.episodes.map((e) => e.id), ['1', '2', '4']);
      expect(show.fullEpisodes.map((e) => e.id), ['2', '4']);
      expect(show.boundaryEpisode(first: true), isNull);
      expect(show.publishedIds, ['1', '2', '3', '4', '5']);
      expect(show.nextEpisodeIndex(1), isNull);
      expect(show.previousEpisodeIndex(1), isNull);
      expect(show.endsSeasonAt(1), isFalse);
      expect(show.startingIndex(selectedId: '1'), 0);
      expect(show.startingIndex(), 1);
      final legacy = Drama(
        id: 'old',
        title: 'Old',
        tags: [],
        episodes: [file('1', 10000, 178000)],
      ).forPlayback({});
      expect(legacy.publishedIds, ['1']);
      expect(legacy.startingIndex(), isNull);
    },
  );
  testWidgets('A sparse catalog opens the current published episode range', (
    tester,
  ) async {
    final ids = List.generate(785, (i) => 'id-${i + 1}');
    final drama = Drama(
      id: 'show',
      title: '剧集',
      tags: const [],
      episodeCount: 785,
      publishedIds: ids,
      episodes: [
        for (final number in [2, 785])
          Episode(
            id: ids[number - 1],
            title: '第$number集',
            url: 'https://example.org/$number.mp4',
            durationMs: 120000,
            listedMs: 120000,
            bytes: 1000,
            sha256: number.toRadixString(16).padLeft(64, '0'),
          ),
      ],
    ).forPlayback({});
    expect(drama.nextEpisodeIndex(0), isNull);
    expect(drama.nextEpisodeIndex(1), isNull);
    expect(drama.endsSeasonAt(1), isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpisodePicker(
            drama: drama,
            current: 1,
            history: const [
              Progress(
                drama: 'show',
                episode: 'id-785',
                positionMs: 65500,
                durationMs: 120000,
                watchedMs: 4000,
                updated: 1,
                completed: false,
              ),
              Progress(
                drama: 'show',
                episode: 'id-2',
                positionMs: 10000,
                durationMs: 10000,
                watchedMs: 10000,
                updated: 2,
                completed: true,
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.text('781–785'), findsOneWidget);
    expect(find.text('续播 1:05'), findsOneWidget);
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '第785集')).selected,
      isTrue,
    );
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '第784集')).enabled,
      isFalse,
    );
    await tester.tap(find.text('781–785'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, '1–15'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '第2集')).enabled,
      isTrue,
    );
    expect(find.text('已看完'), findsNothing);
  });
  test('Offline playback uses the selected encoding’s verified bytes', () {
    final primary = VideoEncoding(
      width: 360,
      height: 640,
      url: 'https://example.org/360.mp4',
      sha256: 'a' * 64,
      bytes: 200,
    );
    final alternate = VideoEncoding(
      width: 1080,
      height: 1920,
      url: 'https://example.org/1080.mp4',
      sha256: 'b' * 64,
      clearKeyUrl: 'https://keys.example.org/hd',
      bytes: 300,
    );
    final source = Episode(
      id: '2',
      title: '第2集',
      sha256: primary.sha256,
      bytes: primary.bytes,
      url: primary.url,
      durationMs: 1000,
      listedMs: 1000,
      encodings: [primary, alternate],
      mirrors: ['https://example.org/mirror.mp4'],
    );
    final hash = 'c' * 64;
    expect(source.withEncoding(alternate).clearKeyUrl, alternate.clearKeyUrl);
    final encrypted = source.withEncoding(alternate);
    final drama = Drama(
      id: 'show',
      title: 'Show',
      tags: const [],
      episodes: [encrypted],
    );
    final clear = drama.forPlayback({}, supportsCenc: false).episodes.single;
    expect(clear.url, primary.url);
    expect(clear.files.single.clearKeyUrl, isNull);
    expect(drama.forPlayback({}).episodes.single.url, alternate.url);
    final playback = source.withPlaybackRenditions({
      alternate.sha256: {'sha256': hash, 'bytes': 450},
    });
    expect(playback.url, primary.url);
    expect(playback.mirrors, source.mirrors);
    final hd = playback.files.last;
    expect(hd.clearKeyUrl, isNull);
    expect(
      (hd.id, hd.bytes, hd.sha256, hd.url, hd.mirrors),
      ('2', 450, hash, 'asset:///assets/renditions/$hash.mp4', null),
    );
    expect(hd.encodings!.last.height, 1920);
    final convertedDefault = source.withPlaybackRenditions({
      primary.sha256: {'sha256': hash, 'bytes': 450},
    });
    expect(convertedDefault.encodings!.first.url, convertedDefault.url);
    expect(convertedDefault.files.length, 2);
    expect(convertedDefault.mirrors, isNull);
  });
}
