import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/catalog_resume.dart';
import 'package:sableen/danmaku.dart';
import 'package:sableen/design.dart';
import 'package:sableen/drama_shelf.dart';
import 'package:sableen/home.dart';
import 'package:sableen/hongguo_session.dart';
import 'package:sableen/library.dart';
import 'package:sableen/playback_shortcuts.dart';
import 'package:sableen/playback_window.dart';
import 'package:sableen/preferences.dart';
import 'package:sableen/series_cache.dart' show maxCachedSeries, seriesCacheKey;
import 'package:sableen/src/rust/api/discovery.dart'
    show PublicSearch, PublicTitle;
import 'package:sableen/src/rust/api/library.dart'
    show Drama, Episode, Progress;
import 'package:sableen/src/rust/api/theater.dart'
    show DanmakuCue, SearchHistoryAction;
import 'package:sableen/src/rust/frb_generated.dart';
import 'package:sableen/theater_navigation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Disk extends Fake implements SharedPreferencesAsync {
  final values = <String, String>{};
  final lists = <String, List<String>>{};
  final writeErrors = <StateError>[];
  @override
  Future<void> setString(String key, String value) async {
    if (writeErrors.isNotEmpty) throw writeErrors.removeAt(0);
    values[key] = value;
  }

  @override
  Future<String?> getString(String key) async => values[key];

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }

  @override
  Future<void> setStringList(String key, List<String> value) async {
    lists[key] = List.of(value);
  }
}

class _StartupLibrary extends Library {
  _StartupLibrary(super.disk);

  int chartRefreshes = 0;

  @override
  Future<List<Drama>> ranked({
    Publisher? publisher,
    bool refresh = false,
  }) async => const [];

  @override
  Future<bool> refreshCharts() async {
    chartRefreshes++;
    return false;
  }
}

class _RankingLibrary extends Library {
  _RankingLibrary(super.disk);
  int rankings = 0;

  @override
  Future<List<Drama>> ranked({Publisher? publisher, bool refresh = false}) {
    rankings++;
    return super.ranked(publisher: publisher, refresh: refresh);
  }
}

class _DiscoveryApi extends Fake implements RustLibApi {
  final packed = <List<Progress>>[];
  String? searchQuery;

  @override
  Future<String> crateApiDiscoveryFetchPublicSearch({
    required String query,
    required int page,
  }) async {
    searchQuery = '$query:$page';
    return '{}';
  }

  @override
  Future<PublicSearch> crateApiDiscoveryDecodePublicSearch({
    required String json,
  }) async => const PublicSearch(
    query: '我只想当纨绔',
    page: 1,
    total: 1,
    pages: 1,
    hasMore: false,
    titles: [
      PublicTitle(
        id: '7692348059732151321',
        title: '我只想当纨绔，却成一代权臣',
        tags: ['古装', '权谋', '逆袭'],
        cover: null,
        description: '权谋逆袭',
        episodeCount: 488,
        guestKeys: [],
        comic: false,
      ),
    ],
  );

  @override
  Future<Uint8List> crateApiLibraryPackHistory({
    required List<Progress> entries,
  }) async {
    packed.add(entries);
    return Uint8List(0);
  }

  @override
  Future<String> crateApiDiscoveryFetchPublicCharts() async =>
      throw StateError('Offline');

  @override
  Future<List<DanmakuCue>> crateApiTheaterParseDanmaku({
    required String json,
  }) async => json == '[{"time_ms":100,"text":"测试"}]'
      ? [const DanmakuCue(timeMs: 100, text: '测试')]
      : throw const FormatException('Unexpected test comments');

  @override
  Future<List<String>> crateApiTheaterUpdateSearchHistory({
    required List<String> history,
    required SearchHistoryAction action,
    required String keyword,
  }) async => switch (action) {
    SearchHistoryAction.add => [
      keyword,
      ...history.where((entry) => entry != keyword),
    ],
    SearchHistoryAction.remove =>
      history.where((entry) => entry != keyword).toList(),
    SearchHistoryAction.clear => const [],
  };
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final dispatcher = binding.platformDispatcher;
    dispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: true,
    );
    addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
  });

  testWidgets(
    'Cold start paints playback preparation before an empty catalog',
    (tester) async {
      final disk = _Disk();
      final library = _StartupLibrary(disk);
      final preferences = Preferences(disk);
      addTearDown(library.dispose);
      addTearDown(preferences.dispose);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      await tester.pumpWidget(
        MaterialApp(
          home: Home(
            library: library,
            preferences: preferences,
            autoPlayRecommendations: true,
          ),
        ),
      );
      expect(find.byType(PlaybackStartup), findsOneWidget);
      expect(find.byType(TheaterNavigation), findsNothing);

      await tester.pumpAndSettle();
      expect(find.byType(PlaybackStartup), findsNothing);
      expect(find.byType(TheaterNavigation), findsOneWidget);
      expect(library.chartRefreshes, 1);
    },
  );

  testWidgets(
    'Android small-window preference and system authorization are independent',
    (tester) async {
      final disk = _Disk();
      final preferences = Preferences(disk);
      addTearDown(preferences.dispose);
      final messenger = tester.binding.defaultBinaryMessenger;
      final settingsRequests = <bool>[];
      var allowed = false;
      messenger.setMockMethodCallHandler(displayChannel, (call) async {
        switch (call.method) {
          case 'supportsPip':
            return true;
          case 'isPipAllowed':
            return allowed;
          case 'openAppSettings':
            settingsRequests.add(call.arguments == true);
            return true;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(displayChannel, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Settings(
            preferences,
            bottomInset: 20,
            onClearCache: Library(disk).clearCache,
          ),
        ),
      );
      final settings = find.text('系统应用权限');
      await tester.scrollUntilVisible(settings, 240);
      await tester.pumpAndSettle();
      expect(find.text('未允许'), findsOneWidget);
      final appSwitch = find.widgetWithText(SwitchListTile, '显示小窗播放入口');
      await tester.ensureVisible(appSwitch);
      await tester.tap(appSwitch);
      await tester.pumpAndSettle();
      expect(preferences.allowSmallWindow, isFalse);
      expect(disk.values['allowSmallWindow'], 'false');
      expect(find.text('未允许'), findsOneWidget);

      await tester.tap(find.text('系统画中画授权'));
      await tester.ensureVisible(settings);
      await tester.tap(settings);
      expect(settingsRequests, [true, false]);
      allowed = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('已允许'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(appSwitch).value, isFalse);
    },
    variant: TargetPlatformVariant({TargetPlatform.android}),
  );

  final api = _DiscoveryApi();
  setUpAll(() => RustLib.initMock(api: api));

  testWidgets('Continue Watching opens the exact unfinished episode', (
    tester,
  ) async {
    const episode = Episode(
      id: 'second',
      title: '第2集',
      url: 'https://example.org/second.mp4',
      durationMs: 60000,
      listedMs: 60000,
    );
    const title = Drama(
      id: 'series',
      title: '天台来信',
      tags: [],
      episodes: [episode],
    );
    final library = Library(_Disk())
      ..byId = {title.id: title}
      ..history = [
        const Progress(
          drama: 'missing',
          episode: 'removed',
          positionMs: 9000,
          durationMs: 60000,
          watchedMs: 9000,
          updated: 12,
          completed: false,
        ),
        const Progress(
          drama: 'series',
          episode: 'second',
          positionMs: 30000,
          durationMs: 60000,
          watchedMs: 30000,
          updated: 10,
          completed: false,
        ),
      ];
    addTearDown(library.dispose);
    (Drama, Episode)? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CatalogResume(
            library: library,
            insets: EdgeInsets.zero,
            onOpen: (title, episode) => opened = (title, episode),
          ),
        ),
      ),
    );
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .5,
    );
    await tester.tap(find.text('继续观看'));
    expect(opened, (title, episode));
  });

  testWidgets(
    'Returning to the theater keeps its ranking and reselecting scrolls to top',
    (tester) async {
      final disk = _Disk();
      final library = _RankingLibrary(disk);
      final titles = [
        for (var i = 0; i < 24; i++)
          Drama(
            id: 'scroll-$i',
            title: '剧目 $i',
            tags: const [],
            episodes: const [],
          ),
      ];
      library.dramas = titles;
      library.byId = {for (final title in titles) title.id: title};
      library.publishers = {
        for (final title in titles) title.id: Publisher.hongguo,
      };
      final preferences = Preferences(disk);
      addTearDown(library.dispose);
      addTearDown(preferences.dispose);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        MaterialApp(
          home: Home(library: library, preferences: preferences),
        ),
      );
      await tester.pumpAndSettle();
      ScrollPosition catalogPosition() => tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!
          .position;
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(catalogPosition().pixels, greaterThan(0));

      final rankings = library.rankings;
      expect(rankings, greaterThan(0));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(library.rankings, rankings);

      final navigation = find.byType(TheaterNavigation);
      await tester.tap(
        find.descendant(of: navigation, matching: find.text('剧场')),
      );
      await tester.pumpAndSettle();
      expect(catalogPosition().pixels, 0);

      await tester.tap(
        find.descendant(of: navigation, matching: find.text('历史纪录')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: navigation, matching: find.text('剧场')),
      );
      await tester.pumpAndSettle();
      expect(library.rankings, rankings);
      expect(catalogPosition().pixels, 0);

      final channel = find.widgetWithText(TextButton, '红果短剧');
      await tester.ensureVisible(channel);
      await tester.tap(channel);
      await tester.pumpAndSettle();
      final search = find.byType(SearchBar).hitTestable();
      expect(search, findsNothing);
      final catalog = find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('剧场'),
      );
      await tester.tap(catalog);
      await tester.pumpAndSettle();
      expect(search, findsOneWidget);
      expect(
        tester.widget<TextButton>(channel).statesController?.value,
        contains(WidgetState.selected),
      );
      await tester.enterText(search, '剧目 17');
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(DramaShelf),
          matching: find.text('剧目 17'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('History shows and opens only the latest episode per title', (
    tester,
  ) async {
    const drama = Drama(
      id: 'watch',
      title: '续播测试',
      tags: [],
      episodes: [
        Episode(id: '10000', title: '第1集', url: ''),
        Episode(id: '10001', title: '第2集', url: ''),
      ],
    );
    const finished = Progress(
      drama: 'watch',
      episode: '10000',
      positionMs: 90000,
      durationMs: 90000,
      watchedMs: 90000,
      updated: 1,
      completed: true,
    );
    const ongoing = Progress(
      drama: 'watch',
      episode: '10001',
      positionMs: 65000,
      durationMs: 130000,
      watchedMs: 65000,
      updated: 2,
      completed: false,
    );
    final library = Library(_Disk())..history = const [ongoing, finished];
    addTearDown(library.dispose);
    final selections = <Episode?>[];
    Future<void> show({required bool history, required int columns}) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: CustomScrollView(
                  slivers: [
                    DramaShelf(
                      library: library,
                      titles: const [drama],
                      columns: columns,
                      history: history,
                      emptyText: '',
                      onOpen: (_, _, episode) => selections.add(episode),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    LinearProgressIndicator progress() =>
        tester.widget(find.byType(LinearProgressIndicator));
    final card = find.byKey(const ValueKey('watch'));
    void expectPlaybackButton(String episode, String detail) {
      final node = tester.semantics.find(card);
      expect(node, isSemantics(isButton: true, hasTapAction: true));
      expect(node.role, isNot(ui.SemanticsRole.progressBar));
      expect(node.label, contains(drama.title));
      expect(episode.allMatches(node.label), hasLength(1));
      expect(node.label, contains(detail));
      expect(node.label, isNot(contains('收藏剧目')));
    }

    await show(history: true, columns: 2);
    expect(find.text('第2集 · 1:05'), findsOneWidget);
    expect(progress().value, .5);
    expectPlaybackButton('第2集', '1:05');
    await tester.tap(card);
    await show(history: false, columns: 1);
    expect(progress().value, .5);
    expectPlaybackButton('第2集', '已观看 50%');
    expect(find.text('第2集 · 1:05'), findsNothing);
    library.history = const [finished];
    await show(history: true, columns: 1);
    expect(find.text('第1集 · 已看完'), findsOneWidget);
    expect(progress().value, 1);
    expectPlaybackButton('第1集', '已看完');
    await tester.tap(card);
    expect(selections, [drama.episodes.last, null]);
    await show(history: false, columns: 2);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  test('Memory trim keeps the catalog and history intact', () {
    final library = Library(_Disk());
    const title = Drama(
      id: 'trim',
      title: '剧目',
      tags: [],
      episodes: [Episode(id: '10000', title: '第1集', url: '')],
    );
    library.dramas = const [title];
    library.byId = const {'trim': title};
    library.publishers = const {'trim': Publisher.hongguo};
    library.history = const [
      Progress(
        drama: 'trim',
        episode: '10000',
        positionMs: 1,
        durationMs: 2,
        watchedMs: 1,
        updated: 1,
        completed: false,
      ),
    ];
    library.trimMemory();
    expect(library.byId['trim'], same(title));
    expect(library.history.single.episode, '10000');
  });

  test('eviction drops old episode lists from every index and preserves other cuts', () {
    final library = Library(_Disk());
    addTearDown(library.dispose);
    const title = Drama(id: '12345', title: '剧目', tags: [], episodes: []);
    const cut = Drama(id: '12345', title: '旧版', tags: [], episodes: []);
    library.byId = const {'12345': title};
    library.dramas = const [title];
    library.downloadCatalog = const [cut, title];
    library.posters = const {'12345': 'poster.webp'};
    for (var i = 0; i <= maxCachedSeries; i++) {
      library.adopt(
        Drama(
          id: '${12345 + i}',
          title: '剧目$i',
          tags: const [],
          episodes: const [Episode(id: '23456', title: '第1集', url: '')],
        ),
      );
      if (i == 0) {
        expect(
          library.seasonsFor(library.dramas.first).single.episodes,
          hasLength(1),
        );
      }
    }
    final evicted = library.byId[title.id]!;
    expect(evicted.episodes, isEmpty);
    expect(library.seasonsFor(evicted).single, same(evicted));
    expect(library.dramas.single, same(evicted));
    expect(library.downloadCatalog.first, same(cut));
    expect(library.downloadCatalog.last, same(evicted));
  });

  test('Concurrent episode-list requests coalesce and long sessions release old lists', () async {
    final pending = Completer<Drama>();
    var requests = 0;
    final library = Library(
      _Disk(),
      seriesLoader: (_) {
        requests++;
        return pending.future;
      },
    );
    Drama drama(int id) => Drama(
      id: '$id',
      title: '远程$id',
      tags: const [],
      episodes: const [Episode(id: '10000', title: '第一集', url: '')],
    );
    final first = drama(0);
    final a = library.loadSeries(first), b = library.loadSeries(first);
    pending.complete(first);
    expect(await a, first);
    expect(await b, first);
    expect(requests, 1);
    for (var i = 1; i <= maxCachedSeries; ++i) {
      library.adopt(drama(i));
    }
    expect(library.byId[first.id]?.title, first.title);
    expect(library.byId[first.id]?.episodes, isEmpty);
    expect(library.shouldRefreshSeries(first.id), isTrue);
    expect(
      library.byId.values.where((d) => d.episodes.isNotEmpty).length,
      maxCachedSeries,
    );
  });

  testWidgets('a history ID alone cannot stand in for a missing episode list', (
    tester,
  ) async {
    const title = Drama(
      id: '12345',
      title: '历史剧目',
      tags: [],
      episodeCount: 42,
      publishedIds: ['67890'],
      episodes: [],
    );
    const saved = Progress(
      drama: '12345',
      episode: '67890',
      positionMs: 85000,
      watchedMs: 81000,
      durationMs: 85000,
      updated: 10,
      completed: true,
    );
    var calls = 0;
    final disk = _Disk();
    final library =
        Library(
            disk,
            seriesLoader: (_) async {
              calls++;
              throw 'RATE_LIMIT_COOLDOWN: retry in 60 seconds (HTTP 429)';
            },
          )
          ..dramas = const [title]
          ..byId = {title.id: title}
          ..publishers = {title.id: Publisher.hongguo}
          ..history = const [saved];
    await tester.pumpWidget(
      MaterialApp(
        home: Home(library: library, preferences: Preferences(disk)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('12345')).first);
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('红果已限制请求频率，请稍后再试'), findsOneWidget);
    expect(find.text('在红果官网查看本剧'), findsOneWidget);
    await tester.tap(find.text('分集加载失败，重试'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(library.latest(title.id), same(saved));
    expect(library.byId[title.id], same(title));
  });

  test('An unavailable episode refresh preserves the cached list', () async {
    const cached = Drama(
      id: '7706110640078736408',
      title: '缓存剧目',
      tags: [],
      episodeCount: 1,
      publishedIds: ['7706112726304558105'],
      episodes: [Episode(id: '7706112726304558105', title: '第1集', url: '')],
    );
    const cooldown = 'RATE_LIMIT_COOLDOWN: retry in 60 seconds';
    var calls = 0;
    final library = Library(
      _Disk(),
      seriesLoader: (_) async {
        calls++;
        throw cooldown;
      },
    )..adopt(cached);

    await expectLater(library.loadSeries(cached), throwsA(cooldown));
    expect(library.byId[cached.id], same(cached));
    expect(calls, 1);
    await expectLater(
      library.loadSeries(
        const Drama(id: '1111', title: '新剧', tags: [], episodes: []),
      ),
      throwsA(cooldown),
    );
    expect(calls, 2);
  });

  testWidgets(
    'Motion keeps the active editor mounted and honors reduced motion',
    (tester) async {
      Future<void> show({required bool reduced}) => tester.pumpWidget(
        MaterialApp(
          key: ValueKey(reduced),
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: const Scaffold(
              body: MotionIn(from: Offset(0, 16), child: TextField()),
            ),
          ),
        ),
      );

      final editor = find.byType(EditableText);
      await show(reduced: false);
      final active = tester.state<EditableTextState>(editor);
      final start = tester.getTopLeft(editor).dy;
      await tester.pump(const Duration(milliseconds: 80));
      final moving = tester.getTopLeft(editor).dy;
      await tester.pumpAndSettle();
      final settled = tester.getTopLeft(editor).dy;
      expect(moving, lessThan(start));
      expect(moving, greaterThan(settled));
      expect(tester.state<EditableTextState>(editor), same(active));

      await show(reduced: true);
      expect(tester.getTopLeft(editor).dy, settled);
    },
  );

  testWidgets(
    'A chart title updates from episode lookup to on-demand playback',
    (tester) async {
      const title = Drama(
        id: '7706110640078736408',
        title: '热榜漫剧',
        tags: ['漫剧'],
        episodeCount: 1,
        episodes: [],
      );
      const episode = Episode(id: '7706112726304558105', title: '第1集', url: '');
      final disk = _Disk();
      final library = Library(disk)
        ..dramas = const [title]
        ..byId = {title.id: title}
        ..publishers = {title.id: Publisher.comic};
      await tester.pumpWidget(
        MaterialApp(
          theme: theaterTheme(Brightness.light, null, Palette.monet),
          home: Home(library: library, preferences: Preferences(disk)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('打开加载分集'), findsOneWidget);
      expect(find.text('暂无片源'), findsNothing);

      library.adopt(
        Drama(
          id: title.id,
          title: title.title,
          tags: title.tags,
          episodeCount: title.episodeCount,
          publishedIds: [episode.id],
          episodes: [episode],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('按需播放 1 集'), findsOneWidget);
      expect(find.text('打开加载分集'), findsNothing);
    },
  );

  test('Remote search falls back to the website index', () async {
    final library = Library(
      _Disk(),
      appSearch: (_) async => throw StateError('App search offline'),
    );
    final results = await library.searchOnline('我只想当纨绔');
    expect(api.searchQuery, '我只想当纨绔:1');
    expect(results.first.title, '我只想当纨绔，却成一代权臣');
    expect(library.byId['7692348059732151321']?.episodeCount, 488);
  });

  test(
    'Concurrent guest lookups share registration and persist it before use',
    () async {
      final disk = _Disk();
      final session = HongguoSession(disk);
      final first = Completer<String>();
      var registrations = 0;
      Future<String> register(String saved) {
        expect(saved, isEmpty);
        registrations++;
        return first.future;
      }

      final failedLookup = session.load(register).then<void>((profile) {
        expect(disk.values.values.single, profile);
        throw StateError('Episode lookup failed');
      });
      final failure = expectLater(failedLookup, throwsStateError);
      final following = session.load(register);
      first.complete('registered');
      await failure;
      expect(await following, 'registered');
      expect(await session.load(register), 'registered');
      expect(registrations, 1);
      expect(
        await HongguoSession(disk).load((saved) async {
          expect(saved, 'registered');
          return saved;
        }),
        'registered',
      );
    },
  );

  test('A failed shared registration releases the next attempt', () async {
    final disk = _Disk();
    final session = HongguoSession(disk);
    final first = Completer<String>();
    final started = Completer<void>();
    final failed = session.load((profile) {
      expect(profile, isEmpty);
      started.complete();
      return first.future;
    });
    await started.future;
    final pending = session.load((_) async => fail('Duplicate registration'));
    final failure = expectLater(failed, throwsA(isA<TimeoutException>()));
    final sharedFailure = expectLater(
      pending,
      throwsA(isA<TimeoutException>()),
    );
    first.completeError(TimeoutException('Offline'));
    await Future.wait([failure, sharedFailure]);
    final recovered = await session.load((profile) async {
      expect(profile, isEmpty);
      return 'recovered';
    });
    expect(recovered, 'recovered');
    expect(disk.values.values.single, 'recovered');
  });

  test(
    'Timed-out callers leave registration available to the next lookup',
    () async {
      final disk = _Disk();
      final session = HongguoSession(disk);
      final registration = Completer<String>();
      final initial = session.load((_) => registration.future);
      await expectLater(
        initial.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      final following = session.load(
        (_) async => fail('Duplicate registration'),
      );
      registration.complete('kept');
      expect(await following, 'kept');
      expect(disk.values.values.single, 'kept');
    },
  );

  test(
    'A reset discards an obsolete registration that completes later',
    () async {
      final disk = _Disk();
      final session = HongguoSession(disk);
      final registration = Completer<String>();
      final started = Completer<void>();
      final previous = session.load((_) {
        started.complete();
        return registration.future;
      });
      final discarded = expectLater(previous, throwsStateError);
      await started.future;
      await session.reset();
      expect(await session.load((_) async => 'new'), 'new');
      registration.complete('obsolete');
      await discarded;
      expect(disk.values.values.single, 'new');
    },
  );

  test(
    'Matching in-flight searches share the request and result cache',
    () async {
      var requests = 0;
      final library = Library(
        _Disk(),
        appSearch: (query) {
          requests++;
          return api.crateApiDiscoveryDecodePublicSearch(json: '{}');
        },
      );
      final results = await Future.wait([
        library.searchOnline(' 我只想当纨绔 '),
        library.searchOnline('我只想当纨绔'),
      ]);
      expect(results.first.single.id, results.last.single.id);
      expect(
        (await library.searchOnline('我只想当纨绔')).single.id,
        results.last.single.id,
      );
      expect(requests, 1);
    },
  );

  test(
    'Search eviction preserves watched titles and refetches incomplete pages',
    () async {
      var requests = 0;
      final library = Library(
        _Disk(),
        appSearch: (query) async {
          requests++;
          return PublicSearch(
            query: query,
            page: 1,
            total: 100,
            pages: 1,
            hasMore: false,
            titles: [
              for (var i = 0; i < 100; i++)
                PublicTitle(
                  id: '$query-$i',
                  title: '$query 第$i部',
                  tags: const [],
                  cover: null,
                  description: null,
                  episodeCount: 5,
                  guestKeys: const [],
                  comic: false,
                ),
            ],
          );
        },
      );
      await library.searchOnline('春风');
      library.history = const [
        Progress(
          drama: '春风-0',
          episode: '1',
          positionMs: 2000,
          durationMs: 5000,
          watchedMs: 2000,
          updated: 100,
          completed: false,
        ),
      ];
      for (final query in ['夏雨', '秋日', '冬雪', '暮色']) {
        await library.searchOnline(query);
      }
      expect(library.byId.containsKey('春风-0'), isTrue);
      expect(library.byId.containsKey('春风-1'), isFalse);
      expect(library.publishers.containsKey('春风-1'), isFalse);
      expect(await library.searchOnline('春风'), hasLength(100));
      expect(requests, 6);
    },
  );

  testWidgets(
    'Timed comments animate only near cues and freeze on pause or reduced motion',
    (tester) async {
      final position = ValueNotifier(0);
      addTearDown(position.dispose);
      Future<void> show(double rate, {bool reduced = false}) =>
          tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(disableAnimations: reduced),
              child: DanmakuOverlay(
                position: position,
                rate: rate,
                settings: const DanmakuSettings(
                  cues: [DanmakuCue(timeMs: 2000, text: '新一集')],
                ),
              ),
            ),
          );
      await show(1.5);
      expect(tester.hasRunningAnimations, isFalse);
      position.value = 2100;
      await tester.pump();
      expect(tester.hasRunningAnimations, isTrue);
      await show(0);
      expect(tester.hasRunningAnimations, isFalse);
      await show(1.5, reduced: true);
      expect(tester.hasRunningAnimations, isFalse);
      await show(1.5);
      await tester.pump();
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.hasRunningAnimations, isFalse);
      position.value = 12000;
      await tester.pump();
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  test('An empty App page falls back to the website index', () async {
    final library = Library(
      _Disk(),
      appSearch: (query) async => PublicSearch(
        query: query,
        page: 1,
        total: 0,
        pages: 1,
        hasMore: false,
        titles: const [],
      ),
    );
    final results = await library.searchOnline('我只想当纨绔');
    expect(api.searchQuery, '我只想当纨绔:1');
    expect(results.first.title, '我只想当纨绔，却成一代权臣');
  });

  test('The signed App index feeds the same catalog', () async {
    final library = Library(
      _Disk(),
      appSearch: (query) async => PublicSearch(
        query: query,
        page: 1,
        total: 2,
        pages: 1,
        hasMore: false,
        titles: const [
          PublicTitle(
            id: '7704310311649545278',
            title: '我只想当纨绔，却成一代权臣第二季',
            tags: ['古装'],
            cover: null,
            description: null,
            episodeCount: 288,
            guestKeys: [],
            comic: false,
          ),
        ],
      ),
    );
    final results = await library.searchOnline('我只想当纨绔');
    expect(results.first.title, '我只想当纨绔，却成一代权臣第二季');
    expect(library.byId['7704310311649545278']?.episodeCount, 288);
  });

  testWidgets('The theater gives the search keyboard its own space', (
    tester,
  ) async {
    final disk = _Disk();
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      MaterialApp(
        home: Home(library: Library(disk), preferences: Preferences(disk)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TheaterNavigation), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(find.byType(SearchBar), findsOneWidget);
    expect(find.byType(TheaterNavigation), findsNothing);

    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.byType(TheaterNavigation), findsOneWidget);
  });

  test('Progress writes coalesce the latest snapshot and persist a subsequent clear', () async {
    final library = Library(_Disk());
    api.packed.clear();
    for (var i = 1; i <= 512; i++) {
      library.record(
        Progress(
          drama: 'one',
          episode: 'ep',
          positionMs: i,
          watchedMs: i,
          durationMs: 1000,
          updated: i,
          completed: false,
        ),
      );
    }
    await library.pendingWrites;
    expect(api.packed.single.single.watchedMs, 512);
    await library.clearHistory();
    expect(api.packed.length, 2);
    expect(api.packed.last, isEmpty);
  });

  test(
    'The daily ranking is repeatable and quick skips survive a cache clear',
    () async {
      final disk = _Disk();
      var now = DateTime(2026, 2, 1, 20);
      final library = Library(disk, clock: () => now);
      library.dramas = [
        for (var i = 0; i < 20; i++)
          Drama(id: '$i', title: '剧目$i', tags: const [], episodes: const []),
      ];
      library.byId = {for (final drama in library.dramas) drama.id: drama};
      final first = await library.ranked();
      expect(await library.ranked(), first);
      now = DateTime(2026, 2, 2, 1);
      expect(await library.ranked(), isNot(first));
      await library.recordRecommendationSkip(first.first);
      final stored = disk.values['recommendations.skips.v1'];
      expect(stored, contains('"${first.first.id}"'));
      expect((await library.ranked()).last, first.first);
      await library.clearCache();
      expect(disk.values['recommendations.skips.v1'], stored);
      await library.clearHistory();
      expect(disk.values['recommendations.skips.v1'], '{}');
    },
  );

  test(
    'Seven-day expiry clears only cache records and retires pending loads',
    () async {
      final disk = _Disk();
      final pending = Completer<Drama>();
      final library = Library(disk, seriesLoader: (_) => pending.future);
      const title = Drama(id: '98765', title: '剧目', tags: ['悬疑'], episodes: []);
      const progress = Progress(
        drama: '98765',
        episode: '12345',
        positionMs: 12000,
        durationMs: 60000,
        watchedMs: 11000,
        updated: 1700000000,
        completed: false,
      );
      final start = DateTime.utc(2026, 1, 1);
      expect(await library.clearExpiredCache(now: start), isFalse);
      library.adopt(title);
      await library.toggleFavorite(title.id);
      library.record(progress);
      await library.pendingWrites;
      await disk.setString('discovery.public.v1', 'cached chart');
      await disk.setString('download-test', 'saved media');
      await disk.setString('language', 'Hans');
      final keys = disk.values.keys.toSet();
      expect(keys, containsAll([seriesCacheKey, 'history.titles.v1']));
      final inFlight = library.loadSeries(title);
      final due = start.add(Library.cacheLifetime);
      expect(
        await library.clearExpiredCache(
          now: due.subtract(const Duration(milliseconds: 1)),
        ),
        isFalse,
      );
      expect(await library.clearExpiredCache(now: due), isTrue);
      pending.complete(title);
      await inFlight;
      expect(
        disk.values.keys,
        unorderedEquals(
          keys.difference({seriesCacheKey, 'discovery.public.v1'}),
        ),
      );
      expect(library.latest(title.id), same(progress));
      expect(library.favorites.value, {title.id});
      expect(await library.clearExpiredCache(now: due), isFalse);
    },
  );

  testWidgets('Settings clears the cache with progress and a result', (
    tester,
  ) async {
    final pending = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        supportedLocales: appLocales,
        home: Settings(
          Preferences(_Disk()),
          bottomInset: 0,
          onClearCache: () {
            calls++;
            return pending.future;
          },
        ),
      ),
    );
    final clear = find.text('Clear cache');
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await tester.pump();
    expect(calls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(clear);
    expect(calls, 1);
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('Cache cleared'), findsOneWidget);
  });

  testWidgets('Applying timed comments returns the imported cues', (
    tester,
  ) async {
    DanmakuSettings? settings;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async =>
                  settings = await showDialog<DanmakuSettings>(
                    context: context,
                    builder: (_) =>
                        const DanmakuSettingsDialog(initial: DanmakuSettings()),
                  ),
              child: const Text('Open comments'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open comments'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      '[{"time_ms":100,"text":"测试"}]',
    );
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(settings?.cues.single.text, '测试');
  });

  test(
    'Favorite writes preserve order, survive restart and recover from an error',
    () async {
      final disk = _Disk();
      final library = Library(disk);
      await Future.wait([
        library.toggleFavorite('short'),
        library.toggleFavorite('comic'),
        library.toggleFavorite('short'),
      ]);
      expect(library.favorites.value, {'comic'});
      disk.writeErrors.add(StateError('Storage is unavailable'));
      await expectLater(library.toggleFavorite('comic'), throwsStateError);
      expect(library.favorites.value, {'comic'});
      await library.toggleFavorite('short');
      final restored = Library(disk);
      await restored.restoreFavorites();
      expect(restored.favorites.value, {'comic', 'short'});
    },
  );

  testWidgets('Favorites combine with the genre query and publisher filter', (
    tester,
  ) async {
    final disk = _Disk();
    final library = Library(
      disk,
      appSearch: (_) => api.crateApiDiscoveryDecodePublicSearch(json: '{}'),
    );
    const drama = Drama(
      id: 's',
      title: '第一部剧',
      tags: ['Adventure'],
      episodes: [],
    );
    const comic = Drama(
      id: 'c',
      title: '第一部漫劇',
      tags: ['Adventure'],
      episodes: [],
    );
    library.dramas = [drama, comic];
    library.byId = {'s': drama, 'c': comic};
    library.publishers = {'s': Publisher.hongguo, 'c': Publisher.comic};
    library.posters = {
      's': 'assets/brand/sableen.png',
      'c': 'assets/brand/sableen.png',
    };
    await tester.pumpWidget(
      MaterialApp(
        locale: hant,
        supportedLocales: const [hans, hant],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: Home(library: library, preferences: Preferences(disk)),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '猜你喜歡'))
          .statesController
          ?.value,
      contains(WidgetState.selected),
    );
    final card = find.descendant(
      of: find.byType(DramaShelf),
      matching: find.byKey(ValueKey(drama.id)),
    );
    await tester.tap(
      find.descendant(of: card, matching: find.byTooltip('收藏劇目')),
    );
    await tester.pumpAndSettle();
    expect(library.favorites.value, {'s'});
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.widgetWithText(FilterChip, '收藏'), findsNothing);
    await tester.tap(find.widgetWithText(NavigationDestination, '收藏'));
    await tester.pumpAndSettle();
    final editor = tester.state<EditableTextState>(find.byType(EditableText));
    await tester.enterText(find.byType(SearchBar), 'ADVENTURE');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text(drama.title), findsOneWidget);
    expect(find.text(comic.title), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '紅果漫劇'));
    await tester.pumpAndSettle();
    expect(
      tester.state<EditableTextState>(find.byType(EditableText)),
      same(editor),
    );
    expect(find.text(drama.title), findsNothing);
    expect(find.text('沒有符合的收藏'), findsOneWidget);
  });

  testWidgets(
    'All three channels rank and refresh from the local catalog while offline',
    (tester) async {
      final disk = _Disk();
      final library = _RankingLibrary(disk);
      library.dramas = [
        for (var i = 0; i < 40; i++)
          Drama(id: '$i', title: '剧目 $i', tags: const [], episodes: const []),
      ];
      library.byId = {for (final title in library.dramas) title.id: title};
      library.publishers = {
        for (final (i, d) in library.dramas.indexed)
          d.id: Publisher.values[i % 2],
      };
      await tester.pumpWidget(
        MaterialApp(
          home: Home(library: library, preferences: Preferences(disk)),
        ),
      );
      await tester.pumpAndSettle();
      List<String> order() => tester
          .widget<DramaShelf>(find.byType(DramaShelf))
          .titles
          .map((title) => title.id)
          .toList();
      expect(find.bySubtype<SegmentedButton>(), findsOneWidget);
      expect(find.text('全部'), findsNothing);
      for (final (label, publisher) in [
        ('猜你喜欢', null),
        ('红果短剧', Publisher.hongguo),
        ('红果漫剧', Publisher.comic),
      ]) {
        await tester.tap(find.widgetWithText(TextButton, label));
        await tester.pumpAndSettle();
        final first = order();
        void checkChannel(List<String> ids) {
          expect(ids.toSet(), hasLength(ids.length));
          if (publisher == null) {
            expect(ids, hasLength(25));
            for (var i = 0; i < ids.length; i += 5) {
              final group = ids
                  .skip(i)
                  .take(5)
                  .map((id) => library.publishers[id]);
              expect(group.where((p) => p == Publisher.comic), hasLength(4));
              expect(group.where((p) => p == Publisher.hongguo), hasLength(1));
            }
          } else {
            expect(
              ids,
              unorderedEquals(
                library.byId.keys.where(
                  (id) => library.publishers[id] == publisher,
                ),
              ),
            );
          }
        }

        checkChannel(first);
        final before = library.rankings;
        await tester.tap(
          find.descendant(
            of: find.byType(TheaterNavigation),
            matching: find.text('剧场'),
          ),
        );
        await tester.pumpAndSettle();
        expect(library.rankings, greaterThan(before));
        checkChannel(order());
        expect(order().first, isNot(first.first));
      }
    },
  );

  testWidgets('Long pressing a card shows the matching publisher synopsis', (
    tester,
  ) async {
    final disk = _Disk();
    final library = Library(disk);
    const title = Drama(
      id: '7692348059732151321',
      title: '我只想当纨绔，却成一代权臣',
      tags: ['古装', '权谋', '古装'],
      episodes: [],
    );
    library.dramas = [title];
    library.byId = {title.id: title};
    library.posters = {title.id: 'assets/brand/sableen.png'};
    await tester.pumpWidget(
      MaterialApp(
        home: Home(library: library, preferences: Preferences(disk)),
      ),
    );
    await tester.pumpAndSettle();
    final card = find.byKey(ValueKey(title.id));
    await tester.longPress(
      find.descendant(of: card, matching: find.byType(InkWell)).first,
    );
    await tester.pumpAndSettle();
    expect(api.searchQuery, '${title.title}:1');
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    for (final label in ['剧情简介', '古装', '权谋', '逆袭', '488 集', '权谋逆袭']) {
      expect(
        find.descendant(of: sheet, matching: find.text(label)),
        findsOneWidget,
      );
    }
    expect(tester.takeException(), isNull);
  });

  test('Playback speed survives restart and corrupted preferences use normal speed', () async {
    final disk = _Disk();
    final preferences = Preferences(disk);
    for (final rate in [1.25, 1.5]) {
      await preferences.save('playbackRate', rate.toString());
      final restored = Preferences(disk);
      await restored.restore();
      expect(restored.playbackRate, rate);
    }
    disk.values['playbackRate'] = 'NaN';
    await preferences.restore();
    expect(preferences.playbackRate, 1);
  });

  test(
    'Completed series lead to related on-demand titles across repeated cycles',
    () async {
      Drama drama(String id, String title, String tag) => Drama(
        id: id,
        title: title,
        tags: [tag],
        episodes: const [Episode(id: '1234567', title: '第一集', url: '')],
      );
      final season = drama('a', '纨绔世子，我的目标是娶公主', '古装');
      final sequel = drama('b', '纨绔世子，我的目标是娶公主第二季', '古装');
      final related = drama('c', '纨绔世子，调教大魏', '古装');
      final other = drama('d', '厨房食谱', '厨房');
      final library = Library(_Disk())
        ..dramas = [season, sequel, related, other];
      library.byId = {for (final d in library.dramas) d.id: d};
      expect(await library.followingSeason(season), sequel);
      expect(await library.followingSeason(sequel), isNull);
      expect(
        await library.nextDrama(sequel, {'a', 'b'}, active: () => true),
        related,
      );
      expect(
        await library.nextDrama(related, {'a', 'b', 'c'}, active: () => true),
        season,
      );
      expect(
        await library.nextDrama(sequel, {'a', 'b', 'c'}, active: () => false),
        isNull,
      );
      library.history = [
        Progress(
          drama: season.id,
          episode: season.episodes.first.id,
          positionMs: 1000,
          durationMs: 1000,
          watchedMs: 800,
          updated: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          completed: true,
        ),
      ];
      expect(await library.resumeSeason(season), sequel);
      final ranked = await library.ranked();
      expect(ranked.indexOf(related), lessThan(ranked.indexOf(other)));
    },
  );

  testWidgets('A submitted recent search can be reused and cleared', (
    tester,
  ) async {
    final disk = _Disk();
    final library = Library(
      disk,
      appSearch: (_) => api.crateApiDiscoveryDecodePublicSearch(json: '{}'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Home(library: library, preferences: Preferences(disk)),
      ),
    );
    await tester.pumpAndSettle();
    final bar = find.byType(SearchBar);
    await tester.enterText(bar, '家庭');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tester.enterText(bar, '悬疑');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(disk.lists.values.single, ['悬疑', '家庭']);
    await tester.tap(find.byTooltip('最近搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('家庭'));
    await tester.pumpAndSettle();
    expect(find.text('家庭'), findsOneWidget);
    expect(library.recentSearches.value, ['家庭', '悬疑']);
    await tester.tap(find.byTooltip('最近搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除 悬疑'));
    await tester.pumpAndSettle();
    expect(library.recentSearches.value, ['家庭']);
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(disk.lists.values.single, isEmpty);
  });

  testWidgets(
    'Playback keys distinguish a held key from another episode step',
    (tester) async {
      final episodes = <int>[];
      final seeks = <int>[];
      var toggles = 0;
      var fullscreenToggles = 0;
      var pickerToggles = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackShortcuts(
            onToggle: () => toggles++,
            onEpisode: episodes.add,
            onSeek: seeks.add,
            onFullscreen: () => fullscreenToggles++,
            onPicker: () => pickerToggles++,
            child: const SizedBox(),
          ),
        ),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(toggles, 1);
      expect(fullscreenToggles, 1);
      expect(pickerToggles, 1);
      expect(episodes, [1, -1]);
      expect(seeks, [-10000, 10000]);
    },
  );

  testWidgets('Glass follows the content directly under the bottom bar', (
    tester,
  ) async {
    final boundary = GlobalKey();
    final controller = ScrollController();
    addTearDown(controller.dispose);
    for (final brightness in Brightness.values) {
      for (final mode in [Glass.aero, Glass.liquid]) {
        final theme = theaterTheme(brightness, null, Palette.monet);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Center(
                child: RepaintBoundary(
                  key: boundary,
                  child: SizedBox(
                    width: 360,
                    height: 300,
                    child: Stack(
                      children: [
                        ListView(
                          controller: controller,
                          padding: EdgeInsets.zero,
                          children: const [
                            SizedBox(
                              height: 220,
                              child: ColoredBox(color: Colors.blue),
                            ),
                            SizedBox(
                              height: 100,
                              child: ColoredBox(color: Color(0xffff0000)),
                            ),
                            SizedBox(
                              height: 100,
                              child: ColoredBox(color: Color(0xff00ff00)),
                            ),
                            SizedBox(
                              height: 100,
                              child: ColoredBox(color: Colors.white),
                            ),
                            SizedBox(
                              height: 100,
                              child: ColoredBox(color: Colors.black),
                            ),
                          ],
                        ),
                        Align(
                          alignment: Alignment.bottomCenter,
                          child: TheaterNavigation(
                            mode: mode,
                            index: 0,
                            select: (_) {},
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        Future<Color> sample(double offset, {int x = 180, int y = 263}) async {
          controller.jumpTo(offset);
          await tester.pumpAndSettle();
          final layer =
              boundary.currentContext!.findRenderObject()
                  as RenderRepaintBoundary;
          final pixels = await tester.runAsync(() async {
            final image = await layer.toImage();
            try {
              return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
            } finally {
              image.dispose();
            }
          });
          // Inside the transparent bar, between two destination icons.
          final start = 4 * (y * 360 + x);
          return Color.fromARGB(
            255,
            pixels!.getUint8(start),
            pixels.getUint8(start + 1),
            pixels.getUint8(start + 2),
          );
        }

        final red = await sample(0);
        final green = await sample(100);
        expect(red.r - green.r, greaterThan(18 / 255), reason: mode.name);
        expect(green.g - red.g, greaterThan(18 / 255), reason: mode.name);
        expect(
          await sample(0, x: 14, y: 226),
          const Color(0xffff0000),
          reason: 'The upper corner is outside the stadium',
        );
        for (final offset in [200.0, 300.0]) {
          final bg = await sample(offset, y: 274);
          final a = theme.colorScheme.onSurface.computeLuminance(),
              b = bg.computeLuminance();
          expect(
            a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05),
            greaterThanOrEqualTo(4.5),
            reason:
                '$mode $brightness at $offset: $bg vs ${theme.colorScheme.onSurface} on ${theme.colorScheme.surface}',
          );
        }
        if (mode == Glass.aero) {
          final reflection = await sample(300, y: 251);
          final tint = await sample(300, y: 255);
          expect(
            reflection.computeLuminance() - tint.computeLuminance(),
            greaterThan(.01),
            reason:
                'Aero has a visible reflection above the tint in $brightness',
          );
        }
      }
    }
  });
  testWidgets(
    'High contrast makes Liquid opaque and reduced motion disables tab animation',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              highContrast: true,
              disableAnimations: true,
            ),
            child: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: TheaterNavigation(
                  mode: Glass.liquid,
                  index: 0,
                  select: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      final root = find.byType(TheaterNavigation);
      expect(
        find.descendant(of: root, matching: find.byType(BackdropFilter)),
        findsNothing,
      );
      expect(
        tester
            .widget<NavigationBar>(find.byType(NavigationBar))
            .animationDuration,
        Duration.zero,
      );
    },
  );
  testWidgets(
    'Compact and wide layouts expose history and persist the chosen glass',
    (tester) async {
      final disk = _Disk();
      final settings = Preferences(disk);
      final library = Library(disk);
      addTearDown(() => tester.view.resetPhysicalSize());
      addTearDown(() => tester.view.resetDevicePixelRatio());
      tester.view.devicePixelRatio = 1;
      for (final width in [360.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 760);
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(width),
            locale: hant,
            supportedLocales: const [hans, hant],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: theaterTheme(Brightness.light, null, Palette.monet),
            home: Home(library: library, preferences: settings),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('紅果短劇'), findsOneWidget);
        expect(find.text('紅果漫劇'), findsOneWidget);
        expect(find.text('沒有符合的劇目'), findsOneWidget);
        expect(find.text('猜你喜歡'), findsOneWidget);
        expect(find.byType(NavigationDestination), findsNWidgets(4));
        await settings.save('glass', 'aero');
        await tester.pumpAndSettle();
        final bar = tester.getRect(find.byType(NavigationBar));
        expect(bar.width, width == 360 ? 336 : 480);
        expect(bar.height, 66);
        expect(bar.center.dx, width / 2);
        expect(bar.bottom, 750);
        await tester.tap(find.text('歷史紀錄'));
        await tester.pumpAndSettle();
        expect(find.text('還沒有觀看紀錄'), findsOneWidget);
        await tester.tap(find.text('設定'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('導覽列材質'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('高斯模糊'));
        await tester.pump();
        await tester.tap(find.text('套用'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('劇場佈局'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('一列'),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('套用'));
        await tester.pumpAndSettle();
        final restored = Preferences(disk);
        await restored.restore();
        expect(restored.glass, Glass.blur);
        expect(restored.columns, 1);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Recommendation and channel labels stay in one row on compact screens',
    (tester) async {
      final disk = _Disk();
      final library = _StartupLibrary(disk);
      final preferences = Preferences(disk);
      addTearDown(library.dispose);
      addTearDown(preferences.dispose);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      final labels = ['播放推荐', '猜你喜欢', '红果短剧', '红果漫剧'].map(find.text).toList();
      for (final (width, textScale) in [
        (320.0, 1.0),
        (360.0, 1.0),
        (369.0, 1.0),
        (320.0, 2.0),
      ]) {
        tester.view.physicalSize = Size(width, 760);
        await tester.pumpWidget(
          MaterialApp(
            theme: theaterTheme(Brightness.light, null, Palette.monet),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
            home: Home(
              library: library,
              preferences: preferences,
              autoPlayRecommendations: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final rowCenter = tester.getCenter(labels.first).dy;
        var right = 0.0;
        for (final label in labels) {
          final bounds = tester.getRect(label);
          final paragraph = tester.renderObject<RenderParagraph>(label);
          expect(bounds.left, greaterThanOrEqualTo(right));
          expect(bounds.center.dy, closeTo(rowCenter, 1));
          expect(
            paragraph.getMaxIntrinsicWidth(double.infinity),
            lessThanOrEqualTo(bounds.width + 1),
          );
          expect(paragraph.didExceedMaxLines, isFalse);
          right = bounds.right;
        }
        if (textScale == 1) expect(right, lessThanOrEqualTo(width - 16));
        expect(tester.takeException(), isNull);
      }

      final row = find.ancestor(
        of: labels.first,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is SingleChildScrollView &&
              widget.scrollDirection == Axis.horizontal,
        ),
      );
      await tester.drag(row, const Offset(-350, 0));
      await tester.pumpAndSettle();
      expect(labels.last.hitTestable(), findsOneWidget);
    },
  );

  testWidgets('Theater and settings stay usable at 320dp with 2x text', (
    tester,
  ) async {
    final disk = _Disk();
    final settings = Preferences(disk);
    final library = Library(disk);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    await tester.pumpWidget(
      MaterialApp(
        theme: theaterTheme(Brightness.light, null, Palette.monet),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Home(library: library, preferences: settings),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.widgetWithText(NavigationDestination, '收藏'));
    await tester.pumpAndSettle();
    final title = tester.getRect(find.text('我的收藏'));
    final handoff = tester.getRect(find.byTooltip('接力续看'));
    expect(title.bottom, lessThanOrEqualTo(handoff.top));
    expect(find.byTooltip('下载').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('剧场布局'), findsOneWidget);
  });

  testWidgets('Language and system font selections apply and survive restart', (
    tester,
  ) async {
    final disk = _Disk()..values['language'] = 'Hans';
    final prefs = Preferences(disk);
    await prefs.restore();
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: prefs,
        builder: (context, _) => MaterialApp(
          supportedLocales: appLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          locale: prefs.language.locale,
          theme: theaterTheme(
            Brightness.light,
            null,
            Palette.monet,
            typography: prefs.typography,
          ),
          home: Settings(
            prefs,
            bottomInset: 24,
            onClearCache: Library(disk).clearCache,
          ),
        ),
      ),
    );
    await tester.tap(find.text('界面语言'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English'));
    await tester.pump();
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.text('Interface language'), findsOneWidget);

    await tester.tap(find.text('Interface font'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('System font'));
    await tester.pump();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(find.text('System font'), findsOneWidget);

    final restored = Preferences(disk);
    await restored.restore();
    expect(restored.language, AppLanguage.english);
    expect(restored.typography, AppTypography.system);
    expect(tester.takeException(), isNull);
  });
}
