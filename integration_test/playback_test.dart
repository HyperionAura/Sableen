import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart'
    show LogicalKeyboardKey, PhysicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:sableen/design.dart';
import 'package:sableen/download_queue.dart';
import 'package:sableen/drama_shelf.dart';
import 'package:sableen/episode_media.dart';
import 'package:sableen/episode_picker.dart';
import 'package:sableen/home.dart';
import 'package:sableen/hongguo_playback.dart';
import 'package:sableen/hongguo_public.dart';
import 'package:sableen/hongguo_session.dart'
    show hongguoCooldown, isHongguoIdentityLimited;
import 'package:sableen/library.dart';
import 'package:sableen/native_stream.dart' show systemMediaRoute;
import 'package:sableen/offline.dart' hide prepareCencPlayback;
import 'package:sableen/playback.dart';
import 'package:sableen/playback_chrome.dart';
import 'package:sableen/playback_handoff.dart';
import 'package:sableen/playback_source.dart';
import 'package:sableen/playback_window.dart';
import 'package:sableen/player_open.dart';
import 'package:sableen/preferences.dart';
import 'package:sableen/publisher_sources.dart';
import 'package:sableen/series_cache.dart' show maxCachedSeries;
import 'package:sableen/src/rust/api/hongguo.dart' show HongguoQuality;
import 'package:sableen/src/rust/api/library.dart'
    show Drama, Episode, Progress;
import 'package:sableen/src/rust/api/media.dart';
import 'package:sableen/src/rust/frb_generated.dart';
import 'package:sableen/video_quality.dart';
import 'package:sableen/viewing_interests.dart';
import 'package:shared_preferences/shared_preferences.dart';

part 'playback_checks.dart';

class _TestPreferences extends SharedPreferencesAsync {
  final keys = <String>{};
  final prefix = 'playback-test.${DateTime.now().microsecondsSinceEpoch}.';
  @override
  Future<String?> getString(String key) => super.getString('$prefix$key');
  @override
  Future<void> setString(String key, String value) {
    keys.add('$prefix$key');
    return super.setString('$prefix$key', value);
  }

  @override
  Future<void> remove(String key) => super.remove('$prefix$key');
}

class _BundledCatalogLibrary extends Library {
  _BundledCatalogLibrary(super.disk);

  @override
  Future<void> restore() async {
    await super.restore();
    final exclude = <String>{
      for (final source in await PublisherSource.sources) ...[
        source.catalogId,
        source.editionId,
      ],
    };
    dramas = dramas.where((title) => !exclude.contains(title.id)).toList();
  }

  @override
  Future<bool> refreshCharts() async => false;
}

/// Devices can receive the fixture inline or through an ADB loopback forward.
Future<String> _materializeFixture(String value) async {
  final uri = Uri.tryParse(value);
  final forwarded = uri?.scheme == 'http' && uri?.host == '127.0.0.1';
  if (!forwarded && !value.startsWith('base64:')) return value;
  final directory = await Directory.systemTemp.createTemp('sableen-cenc-');
  addTearDown(() => directory.delete(recursive: true));
  final file = File('${directory.path}/cenc-av.mp4');
  if (forwarded) {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final response = await (await client.getUrl(uri!)).close();
      expect(response.statusCode, HttpStatus.ok);
      await response.pipe(file.openWrite());
    } finally {
      client.close(force: true);
    }
  } else {
    await file.writeAsBytes(base64Decode(value.substring(7)), flush: true);
  }
  return file.path;
}

Future<int> _loopbackStatus(Uri uri) async {
  expect(uri.scheme, 'http');
  expect(uri.host, '127.0.0.1');
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final request = await client.headUrl(uri);
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 5));
    expect(response.headers.value(HttpHeaders.connectionHeader), 'close');
    await response.drain<void>();
    return response.statusCode;
  } finally {
    client.close(force: true);
  }
}

Finder _dramaCard(String id) => find.descendant(
  of: find.byType(DramaShelf),
  matching: find.byKey(ValueKey(id)),
);

Future<void> _searchCatalog(WidgetTester tester, String title) async {
  final search = find.byType(SearchBar).hitTestable();
  expect(search, findsOneWidget);
  final input = tester.testTextInput;
  input.register();
  try {
    await tester.enterText(search, title);
    await tester.pump();
    expect(tester.widget<SearchBar>(search).controller!.text, title);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
  } finally {
    input.unregister();
  }
}

Future<void> _tapDramaCard(WidgetTester tester, String id) async {
  // Editions can share a title. The card's touch target overlays its text.
  final card = _dramaCard(id);
  expect(card, findsOneWidget, reason: 'Missing catalog card for $id');
  await Scrollable.ensureVisible(tester.element(card), alignment: .35);
  await tester.pumpAndSettle();
  await tester.tap(card.hitTestable());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
  });
  setUpAll(() async {
    if (Platform.isWindows) {
      final policy = binding.framePolicy;
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
      try {
        runApp(const SizedBox.shrink());
        await binding.waitUntilFirstFrameRasterized.timeout(
          const Duration(seconds: 10),
        );
        final request = await Process.run('powershell.exe', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          '''
          Add-Type -AssemblyName UIAutomationClient
          \$window = [System.Windows.Automation.AutomationElement]::FromHandle((Get-Process -Id $pid).MainWindowHandle)
          \$null = \$window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
        ''',
        ]);
        expect(request.exitCode, 0, reason: request.stderr.toString());
        final deadline = Stopwatch()..start();
        while (!binding.platformDispatcher.semanticsEnabled &&
            deadline.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          binding.platformDispatcher.semanticsEnabled,
          isTrue,
          reason: 'Windows did not request accessibility',
        );
      } finally {
        binding.framePolicy = policy;
      }
    } else {
      binding.platformDispatcher.semanticsEnabledTestValue = true;
    }
    await RustLib.init();
    await initializePlayback();
  });
  tearDownAll(binding.platformDispatcher.clearSemanticsEnabledTestValue);
  _registerSourceChecks();
  _registerRandomHongguo(binding);
  if (_hongguoDeviceSuite) return;
  _registerPlaybackChecks();

  if (const bool.fromEnvironment('SABLEEN_VERIFY_PUBLISHER_STREAM')) {
    for (final (seriesId, position) in const [
      ('7706512650816982040', Duration(seconds: 45)),
      ('fr-15266', Duration(seconds: 18)),
    ]) {
      testWidgets(
        'A playback handoff opens the shared episode and playhead ($seriesId)',
        (tester) async {
          final disk = _TestPreferences();
          final library = Library(disk);
          addTearDown(() => disk.clear(allowList: disk.keys));
          await library.restore();
          final series = library.byId[seriesId]!;
          final second = series.nextEpisodeIndex(
            series.boundaryEpisode(first: true)!,
          )!;
          final episode = series.episodes[second];
          final incoming = PlaybackHandoff.parse(
            'sableen://handoff/v1?d=${series.id}&e=${episode.id}&p=${position.inMilliseconds}&t=${episode.durationMs}',
          )!;
          final handoffs = ValueNotifier<PlaybackHandoff?>(incoming);
          addTearDown(handoffs.dispose);
          await tester.pumpWidget(
            MaterialApp(
              home: Home(
                library: library,
                preferences: Preferences(disk),
                autoPlayRecommendations: true,
                handoffs: handoffs,
              ),
            ),
          );
          final deadline = Stopwatch()..start();
          while (find.byType(Video).evaluate().isEmpty &&
              deadline.elapsed < const Duration(seconds: 10)) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(tester.widget<Theater>(find.byType(Theater)).initial, second);
          final player = tester
              .widget<Video>(find.byType(Video))
              .controller
              .player;
          try {
            while (player.state.position <
                position - const Duration(seconds: 2)) {
              if (deadline.elapsed > const Duration(seconds: 40) ||
                  player.state.position > const Duration(seconds: 5)) {
                fail(
                  'Handoff did not seek to $position: ${player.state.position}',
                );
              }
              await tester.pump(const Duration(milliseconds: 100));
            }
            expect(
              player.state.duration,
              lessThan(const Duration(seconds: 75)),
            );
            expect(
              player.state.position,
              lessThan(position + const Duration(seconds: 3)),
            );
          } finally {
            await _unmountPlayer(tester, player);
            await library.pendingWrites;
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    testWidgets(
      'Startup recommendations swipe to another premiere and continue in order',
      (tester) async {
        final disk = _TestPreferences();
        final library = Library(disk);
        addTearDown(() => disk.clear(allowList: disk.keys));
        await library.restore();
        final originals = [
          library.byId['7706512650816982040']!,
          library.byId['7701935931787316286']!,
        ];
        library.dramas = originals;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpWidget(
          MaterialApp(
            home: Home(
              library: library,
              preferences: Preferences(disk),
              autoPlayRecommendations: true,
            ),
          ),
        );
        expect(find.byType(DramaShelf), findsNothing);
        Future<void> waitFor(bool Function() condition, String message) async {
          final deadline = Stopwatch()..start();
          while (!condition()) {
            if (deadline.elapsed > const Duration(seconds: 40)) fail(message);
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await waitFor(
          () => find.byType(Video).evaluate().isNotEmpty,
          'Startup did not open the player (lifecycle: ${binding.lifecycleState})',
        );
        final theater = tester.widget<Theater>(find.byType(Theater));
        final first = theater.drama;
        expect(theater.initial, first.boundaryEpisode(first: true));
        expect(find.text('换一部'), findsOneWidget);
        final other = theater.recommendations!.after(first)!;
        expect(
          originals.map((title) => title.id),
          contains(library.catalogId(other.season.id)),
        );
        await tester.pump(const Duration(milliseconds: 350));
        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('center-playback'))),
        );
        await gesture.moveBy(const Offset(0, -30));
        await gesture.moveBy(const Offset(0, -160));
        await gesture.up();
        await tester.pump();
        expect(find.text(other.season.title), findsOneWidget);
        final player = tester
            .widget<Video>(find.byType(Video))
            .controller
            .player;
        final firstEpisode = other.season.episodes[other.index];
        bool playing(Episode episode) =>
            (player.state.duration.inMilliseconds - episode.durationMs!)
                    .abs() <=
                1000 &&
            (player.state.width ?? 0) > 0 &&
            player.state.position > Duration.zero;
        await waitFor(
          () => playing(firstEpisode),
          'Swipe did not start the other premiere',
        );
        expect(player.state.position, lessThan(const Duration(seconds: 10)));
        await player.seek(player.state.duration - const Duration(seconds: 3));
        final next = other.season.nextEpisodeIndex(other.index)!;
        await waitFor(
          () => playing(other.season.episodes[next]),
          'Premiere did not continue into episode two',
        );
        final catalog = find.text('剧场');
        if (catalog.evaluate().isEmpty) {
          await tester.tap(find.byKey(const ValueKey('center-playback')));
          await tester.pump(const Duration(milliseconds: 300));
        }
        await tester.tap(catalog);
        await waitFor(
          () => find.byType(DramaShelf).evaluate().isNotEmpty,
          'Leaving recommendations did not open the catalog',
        );
        expect(find.text('播放推荐'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await library.pendingWrites;
      },
      timeout: const Timeout(Duration(seconds: 100)),
    );
  }

  if (const bool.fromEnvironment('SABLEEN_VERIFY_PREFETCH')) {
    testWidgets('Hongguo reuses the staged session on automatic advance', (
      tester,
    ) async {
      final disk = _TestPreferences();
      final library = Library(disk);
      addTearDown(() => disk.clear(allowList: disk.keys));
      const series = Drama(
        id: '7706110640078736408',
        title: '预缓冲回归',
        tags: [],
        episodes: [
          Episode(id: '7706112726304558105', title: '第1集', url: ''),
          Episode(id: '7706112723335007257', title: '第2集', url: ''),
          Episode(id: '7706112299437657113', title: '第3集', url: ''),
          Episode(id: '7706112729819384857', title: '第4集', url: ''),
        ],
      );
      final sessions = <String>[];
      final opened = <String>[];
      final warmups = <String>[];
      var warmupFailed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: library,
            drama: series,
            initial: 0,
            openCenc: (episode, local, request) async {
              final clock = Stopwatch()..start();
              if (request.warmup) warmups.add(episode.id);
              try {
                final result = await prepareCencPlayback(
                  episode,
                  local,
                  request,
                );
                opened.add(episode.id);
                sessions.add(result!.url);
                debugPrint(
                  'Prepared ${episode.id} in ${clock.elapsedMilliseconds} ms',
                );
                return result;
              } catch (error) {
                if (request.warmup) warmupFailed = true;
                // The bridge can throw a String. Only log known status codes
                // and transport categories, never source addresses or tokens.
                final reason = isHongguoIdentityLimited(error)
                    ? 'guest limit'
                    : error is String &&
                          RegExp(
                            r'^(?:Hongguo playback HTTP \d{3}|publisher range HTTP \d{3}|playback service code -?\d+|(?:playback|publisher|registration) request failed \([A-Za-z]+\))$',
                          ).hasMatch(error)
                    ? error
                    : error.runtimeType;
                debugPrint(
                  'Preparation of ${episode.id} failed after ${clock.elapsedMilliseconds} ms ($reason)',
                );
                rethrow;
              }
            },
          ),
        ),
      );
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      Future<void> until(bool Function() ready) async {
        final clock = Stopwatch()..start();
        while (!ready()) {
          if (clock.elapsed > const Duration(seconds: 60)) {
            fail(
              'Prefetch at ${player.state.position}/${player.state.duration}, '
              'buffer ${player.state.buffer}, opened $opened',
            );
          }
          await tester.pump(const Duration(milliseconds: 80));
        }
      }

      await until(
        () =>
            player.state.position.inSeconds >= 2 &&
            (player.state.width ?? 0) > 0 &&
            !player.state.buffering &&
            player.state.duration.inSeconds > 10,
      );
      expect(sessions.first, player.state.playlist.medias.single.uri);
      final duration = player.state.duration;
      await until(
        () =>
            sessions.length > 1 ||
            warmupFailed ||
            player.state.position >= duration * .5,
      );
      expect(warmups.firstOrNull, series.episodes[1].id);
      expect(player.state.position, lessThan(duration * .5));
      // The publisher can reject a speculative lookup. The staged request
      // must then succeed and the same ordered sessions must still be reused.
      expect(sessions.length, greaterThanOrEqualTo(warmupFailed ? 1 : 2));
      await player.seek(duration * .51);
      await until(() => opened.contains(series.episodes.last.id));
      expect(
        opened,
        series.episodes.map((e) => e.id),
        reason: 'playhead ${player.state.position} of $duration',
      );
      expect(
        player.state.playlist.medias.single.uri == sessions.first,
        isTrue,
        reason:
            'future episodes opened at ${player.state.position} of $duration',
      );
      final point = player.state.position;
      await until(
        () => player.state.position - point > const Duration(seconds: 3),
      );
      await player.seek(duration * .81);
      await until(() => player.state.position >= duration * .86);
      await player.seek(duration - const Duration(seconds: 2));
      final watch = Stopwatch();
      final completed = player.stream.completed
          .where((done) => done)
          .listen((_) => watch.start());
      await until(
        () =>
            player.state.playlist.medias.firstOrNull?.uri == sessions[1] &&
            player.state.position > Duration.zero &&
            player.state.position < const Duration(seconds: 5) &&
            (player.state.width ?? 0) > 0 &&
            !player.state.buffering,
      );
      watch.stop();
      await completed.cancel();
      expect(sessions.length, greaterThanOrEqualTo(series.episodes.length));
      expect(watch.elapsed, greaterThan(Duration.zero));
      final native = player.platform as NativePlayer;
      debugPrint(
        'Prefetched session advanced in ${watch.elapsedMilliseconds} ms, '
        'hwdec=${await native.getProperty('hwdec-current')}',
      );
      await until(() => player.state.position.inSeconds >= 3);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('center-playback'))),
      );
      await gesture.moveBy(const Offset(0, -30));
      await gesture.moveBy(const Offset(0, -160));
      await tester.pump();
      expect(find.text('第3集'), findsOneWidget);
      final swipe = Stopwatch()..start();
      await gesture.up();
      await until(
        () =>
            player.state.playlist.medias.firstOrNull?.uri == sessions[2] &&
            player.state.position > Duration.zero &&
            (player.state.width ?? 0) > 0 &&
            !player.state.buffering,
      );
      swipe.stop();
      expect(
        tester.widget<Video>(find.byType(Video)).controller.player,
        same(player),
      );
      expect(sessions.length, greaterThanOrEqualTo(series.episodes.length));
      debugPrint(
        'Prefetched swipe advanced in ${swipe.elapsedMilliseconds} ms',
      );
      binding.handleMemoryPressure();
      await tester.pump(const Duration(milliseconds: 400));
      final sessionCountAfterPressure = sessions.length;
      expect(await _loopbackStatus(Uri.parse(sessions[3])), 404);
      expect(await _loopbackStatus(Uri.parse(sessions[2])), 200);
      await player.seek(player.state.duration * .55);
      await until(
        () =>
            player.state.position >= player.state.duration * .57 &&
            player.state.playing &&
            !player.state.buffering,
      );
      expect(sessions, hasLength(sessionCountAfterPressure));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
      for (final session in sessions) {
        expect(await _loopbackStatus(Uri.parse(session)), 404);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
  testWidgets('Channel ranking uses real watch time across publishers', (
    _,
  ) async {
    const watched = Drama(
      id: 'watched',
      title: '王府世子',
      tags: ['古装'],
      episodes: [],
    );
    const similar = Drama(
      id: 'similar',
      title: '世子归来',
      tags: ['古装'],
      episodes: [],
    );
    const other = Drama(id: 'other', title: '都市晚餐', tags: ['都市'], episodes: []);
    final library = Library(_TestPreferences())
      ..dramas = [watched, other, similar];
    library.byId = {for (final d in library.dramas) d.id: d};
    library.publishers = {
      watched.id: Publisher.comic,
      similar.id: Publisher.hongguo,
      other.id: Publisher.hongguo,
    };
    library.history = [
      Progress(
        drama: watched.id,
        episode: '1',
        watchedMs: 55000,
        positionMs: 59000,
        durationMs: 60000,
        updated: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        completed: false,
      ),
    ];
    expect(
      (await library.ranked(publisher: Publisher.hongguo)).map((d) => d.id),
      ['similar', 'other'],
    );
    expect((await library.ranked()).first.id, 'similar');
  });
  if (const bool.fromEnvironment('SABLEEN_VERIFY_LIVE_QUALITY')) {
    testWidgets(
      'Live Hongguo mirror keeps the requested quality after a disconnect',
      (tester) async {
        const episode = Episode(
          id: '7706112726304558105',
          title: '第1集',
          url: '',
        );
        final available = await openHongguoMedia(
          episode,
          PlaybackRequest(() => true, shortEdge: 480),
          route: systemMediaRoute,
        );
        await closeCencPlayback(url: available.url);
        expect(available.selected, greaterThan(0));

        // A closed local proxy makes only the first media connection fail.
        final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final disconnected = 'PROXY 127.0.0.1:${proxy.port}';
        await proxy.close();
        final routes = <Uri>[];
        final source = await openHongguoMedia(
          episode,
          PlaybackRequest(
            () => true,
            shortEdge: available.selected,
            exact: true,
          ),
          route: (uri) async {
            routes.add(uri);
            if (routes.length == 2) return disconnected;
            return systemMediaRoute(uri);
          },
        );
        final media = Uri.parse(source.url);
        try {
          expect(routes.length, inInclusiveRange(3, 4));
          expect(routes[1] != routes[2], isTrue);
          if (routes.length == 4) {
            expect(routes.last.scheme, 'https');
            expect(routes.last.host, endsWith('.bdcgslb.com'));
          }
          expect(source.selected, available.selected);
          expect(await _loopbackStatus(media), 200);
        } finally {
          await closeCencPlayback(url: source.url);
        }
        expect(await _loopbackStatus(media), 404);
      },
    );

    testWidgets('Live Hongguo quality switches keep position, rate and pause', (
      tester,
    ) async {
      final framePolicy = binding.framePolicy;
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
      addTearDown(() => binding.framePolicy = framePolicy);
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      final preferences = Preferences(disk);
      await preferences.save('playbackRate', '1.5');
      const series = Drama(
        id: '7706110640078736408',
        title: '分辨率回归',
        tags: [],
        episodes: [
          Episode(id: '7706112726304558105', title: '第1集', url: ''),
          Episode(id: '7706112723335007257', title: '第2集', url: ''),
        ],
      );
      final unavailable = Completer<PlaybackSource?>();
      var simulateFailure = false;
      Object? preparationError;
      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: library,
            preferences: preferences,
            drama: series,
            initial: 0,
            openCenc: (episode, local, request) async {
              if (simulateFailure &&
                  request.exact &&
                  request.shortEdge == 540) {
                return unavailable.future;
              }
              preparationError = null;
              try {
                return await prepareCencPlayback(episode, local, request);
              } catch (error) {
                preparationError = error;
                rethrow;
              }
            },
          ),
        ),
      );
      final video = tester.widget<Video>(find.byType(Video)).controller;
      final player = video.player;
      final native = player.platform as NativePlayer;
      Uri currentMedia() => Uri.parse(player.state.playlist.medias.single.uri);
      Future<void> until(FutureOr<bool> Function() ready, String step) async {
        final clock = Stopwatch()..start();
        while (!await ready()) {
          if (find.text('分辨率切换失败').evaluate().isNotEmpty) {
            fail(
              'Could not prepare $step at ${player.state.position}. '
              '${preparationError ?? 'No stream error reported'}',
            );
          }
          if (clock.elapsed > const Duration(seconds: 90) ||
              find.text('播放失败，重试').evaluate().isNotEmpty) {
            fail(
              '$step at ${player.state.position}, ${player.state.width}×${player.state.height}, playing=${player.state.playing}, buffering=${player.state.buffering}, pause=${await native.getProperty('pause')}, lifecycle=${binding.lifecycleState}',
            );
          }
          await tester.pump(const Duration(milliseconds: 80));
        }
      }

      Future<void> decoded(int height) async {
        await until(
          () async =>
              player.state.height == height &&
              player.state.position.inMilliseconds > 800 &&
              !player.state.buffering &&
              await native.getProperty('vo-configured') == 'yes' &&
              await native.getProperty('height') == '$height',
          '${height}P',
        );
        expect(player.state.rate, 1.5);
        expect(
          tester.widget<Video>(find.byType(Video)).controller,
          same(video),
        );
        debugPrint(
          'Decoded ${player.state.width}×${player.state.height} at ${player.state.position}, playing=${player.state.playing}, rate=${player.state.rate}, hwdec=${await native.getProperty('hwdec-current')}, dropped=${await native.getProperty('frame-drop-count')}',
        );
      }

      Future<void> choose(int height) async {
        final button = find.byKey(const ValueKey('playback-quality'));
        if (button.hitTestable().evaluate().isEmpty) {
          await tester.sendPlaybackKey(LogicalKeyboardKey.keyC);
          await tester.pump(const Duration(milliseconds: 500));
        }
        await tester.tap(button);
        await until(
          () => find.byType(QualityPicker).evaluate().isNotEmpty,
          'show quality picker',
        );
        final route = ModalRoute.of(
          tester.element(find.byType(QualityPicker)),
        )!;
        await until(() => route.animation!.isCompleted, 'open quality picker');
        final picker = tester.widget<QualityPicker>(find.byType(QualityPicker));
        expect(
          picker.choices.singleWhere((c) => c.selected).height,
          player.state.height,
        );
        debugPrint('Available ${picker.choices.map((c) => c.size).join(', ')}');
        final option = find.byKey(ValueKey('quality-$height'));
        await tester.ensureVisible(option);
        await tester.pump();
        expect(option.hitTestable(), findsOneWidget);
        debugPrint('Selecting ${height}P at ${player.state.position}');
        await tester.tap(option);
        await until(
          () => find.byType(QualityPicker).evaluate().isEmpty,
          'close quality picker',
        );
      }

      await decoded(540);
      await tester.sendPlaybackKey(LogicalKeyboardKey.keyK);
      await until(() => !player.state.playing, 'pause');
      const target = Duration(seconds: 12);
      await player.seek(target).timeout(const Duration(seconds: 15));
      await until(
        () =>
            !player.state.playing &&
            !player.state.buffering &&
            (player.state.position - target).inMilliseconds.abs() < 250,
        'seek to $target',
      );
      final paused = player.state.position;
      for (final height in [1080, 720, 540, 360]) {
        final previous = currentMedia();
        await choose(height);
        await decoded(height);
        if (previous.host == '127.0.0.1') {
          expect(await _loopbackStatus(previous), 404);
        }
        expect(player.state.playing, isFalse);
        expect(
          (player.state.position - paused).inMilliseconds.abs(),
          lessThan(1000),
        );
      }
      await tester.sendPlaybackKey(LogicalKeyboardKey.keyK);
      await until(
        () => player.state.playing && player.state.position > paused,
        'resume',
      );
      final playingSource = currentMedia();
      simulateFailure = true;
      await choose(540);
      final preparing = player.state.position;
      await until(
        () => player.state.position > preparing,
        'continue during preparation',
      );
      unavailable.completeError(
        const HttpException('Selected stream unavailable'),
      );
      await until(
        () => find.text('分辨率切换失败').evaluate().isNotEmpty,
        'show switch failure',
      );
      expect(currentMedia(), playingSource);
      expect(player.state.playing, isTrue);
      expect(player.state.height, 360);
      ScaffoldMessenger.of(tester.element(find.byType(Theater)))
          .removeCurrentSnackBar();
      await tester.pump();
      expect(find.text('分辨率切换失败'), findsNothing);
      await choose(480);
      await decoded(480);
      expect(player.state.playing, isTrue);
      expect(player.state.position, greaterThanOrEqualTo(paused));
      final beforeStep = currentMedia();
      await tester.sendPlaybackKey(LogicalKeyboardKey.arrowDown);
      await until(
        () =>
            tester
                .widget<PlaybackChrome>(find.byType(PlaybackChrome))
                .episode
                .startsWith('第2集') &&
            player.state.playlist.medias.firstOrNull?.uri !=
                beforeStep.toString() &&
            player.state.position.inSeconds < 10,
        'episode 2',
      );
      await decoded(480);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await library.pendingWrites;
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
  if (const bool.fromEnvironment('SABLEEN_VERIFY_LIVE_SEASONS')) {
    testWidgets('Live Hongguo index resolves consecutive seasons', (
      tester,
    ) async {
      final framePolicy = binding.framePolicy;
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
      addTearDown(() => binding.framePolicy = framePolicy);
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await library.restore();
      const title = '纨绔世子，我的目标是娶公主';
      final results = await library.searchOnline('纨绔世子');
      final first = await library.loadSeries(
        results.firstWhere((d) => d.title == title),
      );
      final last = first.boundaryEpisode(first: false)!;
      final preferences = Preferences(disk);
      await preferences.save('playbackRate', '1.5');
      const staged = bool.fromEnvironment('SABLEEN_VERIFY_PREFETCH');
      final sessions = <String>[];
      Future<PlaybackSource?> trackSession(
        Episode episode,
        String? local,
        PlaybackRequest request,
      ) async {
        final source = await prepareCencPlayback(episode, local, request);
        if (request.active() && source != null) sessions.add(source.url);
        return source;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: library,
            drama: first,
            initial: last,
            preferences: preferences,
            openCenc: trackSession,
          ),
        ),
      );
      var player = tester.widget<Video>(find.byType(Video)).controller.player;
      PlaybackChrome chrome() =>
          tester.widget<PlaybackChrome>(find.byType(PlaybackChrome));
      Future<String?> stagePremiere() async {
        if (!staged) return null;
        final original = player.state.playlist.medias.single.uri;
        final start = sessions.indexOf(original);
        expect(start, greaterThanOrEqualTo(0));
        await player.seek(player.state.duration * .51);
        final clock = Stopwatch()..start();
        while (sessions.length <= start + 1) {
          if (clock.elapsed > const Duration(seconds: 60) ||
              player.state.playlist.medias.firstOrNull?.uri != original) {
            fail('Premiere was not prepared during the finale');
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          player.state.playlist.medias.firstOrNull?.uri == original,
          isTrue,
        );
        return sessions[start + 1];
      }

      Future<void> decoded(String label, bool Function() expected) async {
        final time = Stopwatch()..start();
        while (!expected() ||
            player.state.position.inMilliseconds < 800 ||
            (player.state.width ?? 0) <= 0) {
          if (time.elapsed > const Duration(seconds: 110) ||
              find.text('播放失败，重试').evaluate().isNotEmpty) {
            fail(
              '$label at ${player.state.position} of ${player.state.duration}',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(player.state.rate, 1.5);
        debugPrint(
          '$label decoded at ${player.state.position} of ${player.state.duration}',
        );
      }

      await decoded(
        'Season one finale',
        () => player.state.duration.inSeconds > 2,
      );
      final original = player.state.playlist.medias.single.uri;
      final premiere = await stagePremiere();
      await player
          .seek(player.state.duration - const Duration(seconds: 3))
          .timeout(const Duration(seconds: 15));
      await decoded(
        'Season two premiere',
        () =>
            player.state.playlist.medias.firstOrNull?.uri != original &&
            chrome().title == '$title第二季' &&
            library.neighboringSeason(first, 1)?.boundaryEpisode(first: true) !=
                null &&
            player.state.position.inSeconds < 10 &&
            player.state.playing,
      );
      if (staged) {
        expect(player.state.playlist.medias.single.uri == premiere, isTrue);
      }
      final next = library.neighboringSeason(first, 1)!;
      expect(next.title, '$title第二季');
      expect(
        library.latest(first.id, first.episodes[last].id)?.completed,
        isTrue,
      );
      debugPrint(
        '${first.title} ${first.episodes[last].title} → ${next.title} ${next.episodes.first.title}, ${player.state.width}×${player.state.height}',
      );
      final restored = Preferences(disk);
      await restored.restore();
      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            key: ValueKey(next.id),
            library: library,
            drama: next,
            initial: next.boundaryEpisode(first: false)!,
            preferences: restored,
            openCenc: trackSession,
          ),
        ),
      );
      player = tester.widget<Video>(find.byType(Video)).controller.player;
      await decoded(
        'Season two finale',
        () => player.state.duration.inSeconds > 3,
      );
      final related = await stagePremiere();
      await player
          .seek(player.state.duration - const Duration(seconds: 3))
          .timeout(const Duration(seconds: 15));
      await decoded(
        'Related premiere',
        () =>
            chrome().title != next.title &&
            player.state.playing &&
            player.state.position.inSeconds < 10,
      );
      if (staged) {
        expect(player.state.playlist.medias.single.uri == related, isTrue);
      }
      expect(chrome().title, isNot(first.title));
      debugPrint(
        '${next.title} ${next.episodes.last.title} → ${chrome().title} ${chrome().episode}, ${player.state.width}×${player.state.height}',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await library.pendingWrites;
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
  if (const bool.fromEnvironment('SABLEEN_VERIFY_ALL_FULL_MEDIA')) {
    testWidgets('Each available full episode plays in the theater', (
      tester,
    ) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await library.restore();
      await _enterMobileTheater();
      final failures = <String>[];
      var checked = 0;
      debugPrint('SABLEEN_SAMPLE catalog-before rss=${ProcessInfo.currentRss}');
      await tester.pump(const Duration(milliseconds: 300));
      for (final title in library.dramas) {
        for (final edition in library.editionsFor(title)) {
          for (final record in edition.fullEpisodes) {
            final number = edition.publishedIds!.indexOf(record.id) + 1;
            final label = '${edition.id} episode $number (${record.id})';
            final elapsed = Stopwatch()..start();
            await tester.pumpWidget(
              MaterialApp(
                locale: hans,
                supportedLocales: const [hans, hant],
                localizationsDelegates: GlobalMaterialLocalizations.delegates,
                home: Theater(
                  library: library,
                  drama: edition,
                  initial: edition.startingIndex(selectedId: record.id)!,
                ),
              ),
            );
            final player = tester
                .widget<Video>(find.byType(Video))
                .controller
                .player;
            final minimumMs = (record.durationMs! * 3 ~/ 4).clamp(1, 12000);
            final native = player.platform as NativePlayer;
            int? startedMs;
            var passed = false;
            while (elapsed.elapsed < const Duration(seconds: 75)) {
              await tester.pump(const Duration(milliseconds: 250));
              if (find.textContaining('播放失败').evaluate().isNotEmpty) break;
              final state = player.state;
              if (state.position <= Duration.zero ||
                  state.buffering ||
                  (state.width ?? 0) <= 0 ||
                  (state.duration.inMilliseconds - record.durationMs!).abs() >
                      1000) {
                continue;
              }
              final reached = state.position.inMilliseconds >= minimumMs;
              if (startedMs != null && !reached) continue;
              if (await native.getProperty('vo-configured') != 'yes') continue;
              startedMs ??= elapsed.elapsedMilliseconds;
              if (reached) {
                passed = true;
                break;
              }
            }
            final source = player.state.playlist.medias.singleOrNull?.uri;
            final uri = source == null ? null : Uri.tryParse(source);
            final manifest =
                uri?.host == '127.0.0.1' && uri!.path.endsWith('.m3u8');
            final result =
                '$label at ${player.state.position} of ${player.state.duration}, '
                '${player.state.width}x${player.state.height}, startupMs=$startedMs, '
                'hwdec=${await native.getProperty('hwdec-current')}, localManifest=$manifest';
            if (!passed) failures.add(result);
            debugPrint('${passed ? 'PASS' : 'FAIL'} $result');
            checked++;
            await _unmountPlayer(tester, player);
            if (manifest) {
              await expectLater(
                Socket.connect(uri.host, uri.port),
                throwsA(isA<SocketException>()),
              );
            }
            await library.pendingWrites;
          }
        }
      }
      // media_kit defers native mpv destruction for five seconds.
      await tester.pump(const Duration(seconds: 6));
      debugPrint('SABLEEN_SAMPLE catalog-exit rss=${ProcessInfo.currentRss}');
      await tester.pump(const Duration(milliseconds: 300));
      expect(checked, greaterThan(0));
      expect(failures, isEmpty, reason: failures.join('\n'));
    }, timeout: Timeout.none);
  }
  if (const bool.fromEnvironment('SABLEEN_VERIFY_FULL_CATALOG')) {
    testWidgets('Every catalog episode has a selectable full-length source', (
      _,
    ) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await library.restore();
      final gaps = <String>[];
      if (const bool.fromEnvironment('SABLEEN_VERIFY_LIVE_CATALOG') &&
          !await library.refreshCharts()) {
        gaps.add('Live charts could not be refreshed');
      }
      for (final title in library.catalog) {
        for (final edition in library.editionsFor(title)) {
          final order = edition.publishedIds!;
          final total = edition.episodeCount ?? order.length;
          final playable = order.where((id) {
            final index = edition.startingIndex(selectedId: id);
            return index != null && edition.episodes[index].isFullLength;
          }).length;
          if (total == 0 || playable < total) {
            final category = library.publishers[edition.id]!.name;
            final origin = library.isOnlineTitle(edition.id) ? 'online ' : '';
            gaps.add(
              '$origin$category ${edition.title} (${edition.id}): $playable/$total',
            );
          }
        }
      }
      expect(
        gaps,
        isEmpty,
        reason: 'Missing full episodes:\n${gaps.join('\n')}',
      );
    });
  }
  const cencFixture = String.fromEnvironment('SABLEEN_CENC_TEST_FILE');
  if (cencFixture.isNotEmpty) {
    for (final crossTitle in [false, true]) {
      testWidgets(
        crossTitle
            ? 'Native theater can swipe during an uncached title transition'
            : 'Consecutive swipes skip a pending session without reopening it',
        (tester) async {
          final fixture = await _materializeFixture(cencFixture);
          final size = await File(fixture).length();
          final disk = _TestPreferences();
          addTearDown(() => disk.clear(allowList: disk.keys));
          final library = Library(disk);
          final sessions = <String, Uri>{};
          final requests = <String>[];
          final release = Completer<void>();
          PlaybackRequest? pending;
          Episode file(int id, {bool preview = false}) => Episode(
            id: '$id',
            title: '第$id集',
            url: 'https://example.org/$id.mp4',
            bytes: size,
            durationMs: 1000,
            listedMs: preview ? 4000 : 1000,
          );
          final drama = Drama(
            id: 'swipe-test',
            title: '连续切集',
            tags: const [],
            episodes: [
              // A finished preview waits for the viewer. The manual case can
              // start its first swipe even if CI has already played the clip.
              file(1, preview: !crossTitle),
              if (!crossTitle) ...[file(2), file(3)],
            ],
          );
          if (crossTitle) {
            final next = Drama(
              id: 'next-title',
              title: '自动换剧',
              tags: const [],
              episodes: [file(2), file(3)],
            );
            library.dramas = [drama, next];
            library.byId = {drama.id: drama, next.id: next};
          }
          await tester.pumpWidget(
            MaterialApp(
              home: Theater(
                library: library,
                drama: drama,
                initial: 0,
                openCenc: (file, _, request) async {
                  requests.add(file.id);
                  final url = await openCencPlayback(
                    source: fixture,
                    size: size,
                    proxyRoute: 'DIRECT',
                    keysJson: '{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}',
                  );
                  sessions[file.id] = Uri.parse(url);
                  if (file.id == '2') {
                    pending = request;
                    await release.future;
                  }
                  return PlaybackSource(
                    url,
                    preview: file.id == '1' && !crossTitle,
                  );
                },
              ),
            ),
          );
          Player currentPlayer() =>
              tester.widget<Video>(find.byType(Video)).controller.player;
          final player = currentPlayer();
          // Exercise the cold path where no staged title exists at the credits.
          if (crossTitle) binding.handleMemoryPressure();
          await player.setRate(.5);
          Future<void> until(String phase, bool Function() ready) async {
            final clock = Stopwatch()..start();
            while (!ready()) {
              if (clock.elapsed > const Duration(seconds: 12)) {
                fail(
                  '$phase timed out. Requests: $requests. '
                  'Video: ${player.state.width}×${player.state.height}, '
                  'position: ${player.state.position}, '
                  'completed: ${player.state.completed}.',
                );
              }
              await tester.pump(const Duration(milliseconds: 40));
            }
          }

          Future<void> swipe() async {
            await tester.drag(
              find.byKey(const ValueKey('center-playback')),
              const Offset(0, -180),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }

          try {
            if (crossTitle) {
              await until('Automatic title change', () => pending != null);
              expect(library.latest(drama.id)?.completed, isTrue);
              await tester.pump();
            } else {
              await until(
                'First episode playback',
                () =>
                    sessions.containsKey('1') &&
                    player.state.playlist.medias.firstOrNull?.uri ==
                        sessions['1'].toString() &&
                    player.state.width == 48,
              );
              expect(requests, ['1']);
              await swipe();
              await until('First swipe', () => pending != null);
              await tester.pump();
            }
            expect(requests, ['1', '2']);
            expect(pending!.active(), isTrue);
            await swipe();
            await until(
              'Second swipe and decoding',
              () =>
                  sessions.containsKey('3') &&
                  player.state.playlist.medias.firstOrNull?.uri ==
                      sessions['3'].toString() &&
                  player.state.width == 48 &&
                  player.state.position > Duration.zero,
            );
            expect(pending!.active(), isFalse);
            await player.pause();
          } finally {
            release.complete();
          }
          final abandoned = sessions['2']!;
          final closing = Stopwatch()..start();
          while (await _loopbackStatus(abandoned) != 404) {
            if (closing.elapsed > const Duration(seconds: 5)) {
              fail('The superseded playback session was not released');
            }
            await tester.pump(const Duration(milliseconds: 40));
          }
          expect(requests, ['1', '2', '3']);
          expect(currentPlayer(), same(player));
          expect(
            player.state.playlist.medias.single.uri,
            sessions['3'].toString(),
          );
          expect(library.history.any((entry) => entry.episode == '2'), isFalse);
          expect(await _loopbackStatus(sessions['1']!), 404);
          expect(await _loopbackStatus(sessions['3']!), 200);
          await _unmountPlayer(tester, player);
          expect(await _loopbackStatus(sessions['3']!), 404);
          await library.pendingWrites;
        },
      );
    }

    testWidgets('Native theater decodes CENC through loopback', (tester) async {
      final fixture = await _materializeFixture(cencFixture);
      final size = await File(fixture).length();
      final sessions = <Uri>[];
      final secondOpening = Completer<void>();
      final releaseSecond = Completer<void>();
      Object? sessionError;
      Episode episode(String id) => Episode(
        id: id,
        title: 'CENC',
        url: 'https://example.org/fixture.mp4',
        bytes: size,
        durationMs: 1000,
        listedMs: 1000,
      );
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await tester.pumpWidget(
        MaterialApp(
          locale: hans,
          supportedLocales: const [hans, hant],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(accessibleNavigation: true),
            child: child!,
          ),
          home: Theater(
            library: library,
            drama: Drama(
              id: 'cenc-test',
              title: 'CENC',
              tags: const [],
              episodes: [episode('1'), episode('2')],
            ),
            initial: 0,
            openCenc: (file, local, _) async {
              if (file.id == '2' && !secondOpening.isCompleted) {
                secondOpening.complete();
                await releaseSecond.future;
              }
              try {
                if (local != null) throw StateError('Unexpected offline media');
                final url = await openCencPlayback(
                  source: fixture,
                  size: size,
                  proxyRoute: 'DIRECT',
                  keysJson: '{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}',
                );
                sessions.add(Uri.parse(url));
                return PlaybackSource(url);
              } catch (error) {
                sessionError = error;
                rethrow;
              }
            },
          ),
        ),
      );
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      final native = player.platform as NativePlayer;
      await player.setRate(.15);
      final deadline = Stopwatch()..start();
      final picker = find.byType(EpisodePicker);
      final timeline = find.byType(Slider);
      try {
        while (timeline.evaluate().isNotEmpty && !secondOpening.isCompleted) {
          if (deadline.elapsed > const Duration(seconds: 15)) {
            fail(
              'The playback controls did not hide while the first episode was playing',
            );
          }
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(secondOpening.isCompleted, isFalse);
        expect(player.state.playing, isTrue);
        expect(player.state.rate, closeTo(.15, .001));
        while (!secondOpening.isCompleted) {
          if (sessionError != null) {
            fail('Opening the fixture failed: $sessionError');
          }
          if (deadline.elapsed > const Duration(seconds: 30)) {
            fail('Playback never started opening the second episode');
          }
          expect(picker, findsNothing);
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(timeline, findsNothing);
        expect(picker, findsNothing);
      } finally {
        releaseSecond.complete();
      }
      // The second session may already exist while the first is playing.
      while (sessions.length < 2 ||
          player.state.playlist.medias.firstOrNull?.uri !=
              sessions.last.toString() ||
          player.state.width != 48 ||
          player.state.position.inMilliseconds == 0) {
        if (sessionError != null) {
          fail('Opening the synthetic fixture failed: $sessionError');
        }
        if (deadline.elapsed > const Duration(seconds: 30)) {
          fail(
            'CENC decoded ${player.state.width}×${player.state.height} at '
            '${player.state.position} of ${player.state.duration}, '
            '${sessions.length} sessions, ${player.state.playlist.medias.length} tracks, '
            'playing ${player.state.playing}, paused ${await native.getProperty('pause')}, '
            'cache-on-disk ${await native.getProperty('cache-on-disk')}, '
            'playlist-pos ${await native.getProperty('playlist-pos')}',
          );
        }
        await tester.pump(const Duration(milliseconds: 50));
        expect(timeline, findsNothing);
        expect(picker, findsNothing);
      }
      final uri = Uri.parse(player.state.playlist.medias.single.uri);
      final hwdec = await native.getProperty('hwdec-current');
      debugPrint(
        'Fixture video ${player.state.width}×${player.state.height}, '
        'hwdec-current=${hwdec.isEmpty ? 'unreported' : hwdec}',
      );
      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');
      expect(uri, sessions.last);
      expect(uri, isNot(sessions.first));
      expect(player.state.rate, closeTo(.15, .001));
      expect(
        tester.widget<Video>(find.byType(Video)).controller.player,
        same(player),
      );
      expect(
        await (player.platform as NativePlayer).getProperty('cache-on-disk'),
        'no',
      );
      expect(
        await native.getProperty('demuxer-max-back-bytes'),
        '$playbackDemuxBackBytes',
      );
      expect(await _loopbackStatus(sessions.first), 404);
      expect(await _loopbackStatus(uri), 200);
      await tester.sendPlaybackKey(LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      expect(player.state.playing, isFalse);
      expect(timeline.hitTestable(), findsOneWidget);
      await tester.sendPlaybackKey(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(timeline, findsNothing);
      await tester.sendPlaybackKey(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(timeline.hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('选集'));
      await tester.pumpAndSettle();
      expect(picker, findsOneWidget);
      Navigator.of(tester.element(picker)).pop();
      await tester.pumpAndSettle();
      if (Platform.isAndroid &&
          const bool.fromEnvironment('SABLEEN_VERIFY_ANDROID_ROTATION')) {
        expect(await smallWindowAllowed(), isNotNull);
        final theater = find.byType(Theater);
        final rotate = find.widgetWithText(FilledButton, '横屏观看');
        expect(rotate.hitTestable(), findsOneWidget);
        await tester.tap(rotate);
        final rotating = Stopwatch()..start();
        while (MediaQuery.orientationOf(tester.element(theater)) !=
            Orientation.landscape) {
          if (rotating.elapsed > const Duration(seconds: 8)) {
            fail('The Android window never rotated to landscape');
          }
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(
          tester.widget<Video>(find.byType(Video)).controller.player,
          same(player),
        );
        expect(timeline.hitTestable(), findsOneWidget);
      }
      await _unmountPlayer(tester, player);
      final closing = Stopwatch()..start();
      while (await _loopbackStatus(uri) != 404) {
        if (closing.elapsed > const Duration(seconds: 5)) {
          fail('Playback session still open');
        }
        await tester.pump(const Duration(milliseconds: 50));
      }
      await library.pendingWrites;
    });
    testWidgets('Native theater detects an idle decoder after a failed HTTP open', (
      tester,
    ) async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      var requests = 0;
      origin.listen((request) async {
        requests++;
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      });
      final fixture = await _materializeFixture(cencFixture);
      final size = await File(fixture).length();
      var opens = 0;
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      final clock = Stopwatch()..start();
      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: library,
            initial: 0,
            drama: const Drama(
              id: 'failed-open',
              title: 'HTTP',
              tags: [],
              episodes: [
                Episode(
                  id: '1',
                  title: '1',
                  url: 'https://example.org/media.mp4',
                  durationMs: 1000,
                  listedMs: 1000,
                ),
              ],
            ),
            openCenc: (_, _, _) async {
              if (++opens == 1) {
                return PlaybackSource(
                  'http://127.0.0.1:${origin.port}/unavailable.mp4',
                );
              }
              final url = await openCencPlayback(
                source: fixture,
                size: size,
                proxyRoute: 'DIRECT',
                keysJson: '{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}',
              );
              return PlaybackSource(url);
            },
          ),
        ),
      );
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      while (player.state.width != 48 ||
          player.state.position <= Duration.zero) {
        if (clock.elapsed >= const Duration(seconds: 12)) {
          fail(
            'Failed open was not recovered promptly, requests=$requests opens=$opens',
          );
        }
        await tester.pump(const Duration(milliseconds: 60));
      }
      debugPrint(
        'HTTP 502 recovery elapsedMs=${clock.elapsedMilliseconds}, opens=$opens',
      );
      expect(requests, greaterThan(0));
      expect(opens, 2);
      await _unmountPlayer(tester, player);
      await library.pendingWrites;
    });

    testWidgets(
      'Native theater recovers after a silent origin and a transient open failure',
      (tester) async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var requests = 0;
        server.listen((_) => requests++);
        final silent = 'http://127.0.0.1:${server.port}/silent.mp4';
        final fixture = await _materializeFixture(cencFixture);
        final size = await File(fixture).length();
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = Library(disk);
        var opens = 0;
        final configureDecoder = Completer<void>();
        final preferences = Preferences(disk);
        await preferences.save('playbackRate', '1.25');
        await tester.pumpWidget(
          MaterialApp(
            home: Theater(
              library: library,
              preferences: preferences,
              drama: const Drama(
                id: 'stall',
                title: 'CENC',
                tags: [],
                episodes: [
                  Episode(
                    id: '1',
                    title: 'CENC',
                    url: 'https://example.org/test.mp4',
                    durationMs: 1000,
                    listedMs: 1000,
                  ),
                ],
              ),
              initial: 0,
              openCenc: (_, _, _) async {
                if (++opens == 1) {
                  await configureDecoder.future;
                  return PlaybackSource(silent);
                }
                if (opens == 2) {
                  throw const SocketException(
                    'Connection interrupted during lookup',
                  );
                }
                final url = await openCencPlayback(
                  source: fixture,
                  size: size,
                  proxyRoute: 'DIRECT',
                  keysJson: '{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}',
                );
                return PlaybackSource(url);
              },
            ),
          ),
        );
        final player = tester
            .widget<Video>(find.byType(Video))
            .controller
            .player;
        try {
          // Exercise libavformat with persistent HTTP enabled on every runner.
          await (player.platform as NativePlayer).setProperty(
            'stream-lavf-o',
            'multiple_requests=1',
          );
        } finally {
          configureDecoder.complete();
        }
        final deadline = Stopwatch()..start();
        while (player.state.width != 48 ||
            player.state.position <= Duration.zero) {
          if (deadline.elapsed > const Duration(seconds: 45)) {
            fail(
              'Silent origin recovery timed out ($requests requests, $opens opens)',
            );
          }
          expect(find.text('播放失败，重试'), findsNothing);
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(requests, greaterThan(0));
        expect(opens, 3);
        expect(player.state.rate, 1.25);
        final recovered = Uri.parse(player.state.playlist.medias.single.uri);
        expect(await _loopbackStatus(recovered), 200);
        await _unmountPlayer(tester, player);
        await library.pendingWrites;
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }
  _registerResumeAndDownloadChecks(binding);
}

void _registerSourceChecks() {
  testWidgets('An empty playback source does not schedule a reload', (
    tester,
  ) async {
    var opens = 0;
    final library = Library(_TestPreferences());
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Theater(
          library: library,
          drama: const Drama(
            id: 'empty-source',
            title: '空片源',
            tags: [],
            episodes: [Episode(id: '11111', title: '第一集', url: '')],
          ),
          initial: 0,
          openCenc: (_, _, _) async {
            opens++;
            return const PlaybackSource('');
          },
        ),
      ),
    );
    final clock = Stopwatch()..start();
    final unavailable = find.text('本集暂无可用片源');
    while (unavailable.evaluate().isEmpty) {
      if (clock.elapsed > const Duration(seconds: 5)) {
        fail('Missing empty-source status after $opens opens');
      }
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(seconds: 2));
    expect(opens, 1);
    final player = tester.widget<Video>(find.byType(Video)).controller.player;
    expect(player.state.playlist.medias, isEmpty);
    await _unmountPlayer(tester, player);
  });

  testWidgets(
    'Native theater waits for the source cooldown once and cancels stale retries',
    (tester) async {
      final library = Library(_TestPreferences());
      addTearDown(library.dispose);
      final clock = Stopwatch()..start();
      final opens = <(String, Duration)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: library,
            drama: const Drama(
              id: '67890',
              title: '重试',
              tags: [],
              episodes: [
                Episode(id: '11111', title: '第一集', url: ''),
                Episode(id: '22222', title: '第二集', url: ''),
                Episode(id: '33333', title: '第三集', url: ''),
              ],
            ),
            initial: 0,
            openCenc: (episode, _, request) async {
              opens.add((episode.id, clock.elapsed));
              if (episode.id == '33333') throw const SocketException('offline');
              if (episode.id == '11111') {
                throw 'RATE_LIMIT_COOLDOWN: retry in 5 seconds (empty playback response)';
              }
              request.onEpisodePage?.call(
                Uri.https('hongguoduanju.com', '/player/67890/v1_second_video'),
              );
              throw 'RATE_LIMIT_COOLDOWN: retry in 2 seconds';
            },
          ),
        ),
      );
      Future<void> waitFor(Finder status) async {
        while (status.evaluate().isEmpty) {
          if (clock.elapsed > const Duration(seconds: 20)) {
            fail('Missing $status after $opens');
          }
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      final waiting = find.text('正在重新加载');
      await waitFor(waiting);
      for (var i = 0; i < 4; i++) {
        expect(find.textContaining('秒后自动重试'), findsNothing);
        expect(find.text('播放失败，重试'), findsNothing);
        expect(find.text('红果未返回本集的播放地址'), findsNothing);
        expect(find.text('在红果官网查看本剧'), findsNothing);
        await tester.pump(const Duration(seconds: 1));
      }
      await waitFor(find.text('播放失败，重试'));
      expect(find.text('红果未返回本集的播放地址'), findsOneWidget);
      expect(opens.map((e) => e.$1), ['11111', '11111']);
      expect(
        opens.last.$2 - opens.first.$2,
        greaterThanOrEqualTo(const Duration(seconds: 5)),
      );
      debugPrint(
        'Hongguo simulated cooldown retryMs=${(opens.last.$2 - opens.first.$2).inMilliseconds}',
      );
      Future<void> nextEpisode() async {
        final handled = await tester.sendPlaybackKey(
          LogicalKeyboardKey.arrowDown,
        );
        final focus = FocusManager.instance.primaryFocus;
        expect(
          handled,
          isTrue,
          reason: 'focus=$focus lifecycle=${tester.binding.lifecycleState}',
        );
      }

      await nextEpisode();
      await waitFor(waiting);
      expect(find.textContaining('秒后自动重试'), findsNothing);
      expect(find.text('红果暂时无法提供本集，请稍后再试'), findsNothing);
      expect(find.text('在红果官网查看本集'), findsNothing);
      expect(find.text('在红果官网查看本剧'), findsNothing);
      expect(find.text('红果未返回本集的播放地址'), findsNothing);
      await nextEpisode();
      await waitFor(find.text('播放失败，重试'));
      expect(find.text('在红果官网查看本集'), findsNothing);
      expect(find.text('在红果官网查看本剧'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(opens.map((e) => e.$1), [
        '11111',
        '11111',
        '22222',
        '33333',
        '33333',
        '33333',
      ]);
      expect(library.history, isEmpty);
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      await _unmountPlayer(tester, player);
    },
  );
}

void _registerResumeAndDownloadChecks(
  IntegrationTestWidgetsFlutterBinding binding,
) {
  Future<void> swipeDuringResume(
    WidgetTester tester, {
    required bool retry,
  }) async {
    final opens = <String>[];
    final release = Completer<void>();
    PlaybackRequest? pending;
    final library = Library(_TestPreferences());
    addTearDown(library.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Theater(
          library: library,
          drama: const Drama(
            id: 'interrupted',
            title: '断点续播',
            tags: [],
            episodes: [
              Episode(id: '11111', title: '第一集', url: ''),
              Episode(id: '22222', title: '第二集', url: ''),
            ],
          ),
          initial: 0,
          initialPositionMs: 27000,
          openCenc: (episode, _, request) async {
            opens.add(episode.id);
            if (retry && opens.length == 1) {
              throw const SocketException('Interrupted');
            }
            if (episode.id == '11111') {
              pending = request;
              await release.future;
            }
            throw UnsupportedError('No media');
          },
        ),
      ),
    );
    final clock = Stopwatch()..start();
    Future<void> waitUntil(bool Function() ready) async {
      while (!ready()) {
        if (clock.elapsed > const Duration(seconds: 8)) {
          fail('Resume navigation timed out after $opens');
        }
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    try {
      await waitUntil(() => pending != null);
      await tester.pump();
      expect(find.text('0:27 / --:--'), findsOneWidget);
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.value, 0);
      expect(slider.onChanged, isNull);
      await tester.drag(
        find.byKey(const ValueKey('center-playback')),
        const Offset(0, -180),
      );
      await waitUntil(() => opens.last == '22222');
      expect(pending!.active(), isFalse);
    } finally {
      release.complete();
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(opens, ['11111', if (retry) '11111', '22222']);
    expect(library.history, isEmpty);
    final player = tester.widget<Video>(find.byType(Video)).controller.player;
    await _unmountPlayer(tester, player);
  }

  testWidgets(
    'Native theater accepts a swipe while the initial resume is loading',
    (tester) => swipeDuringResume(tester, retry: false),
  );
  testWidgets(
    'Swiping during a retry abandons a stalled resume',
    (tester) => swipeDuringResume(tester, retry: true),
  );
  testWidgets(
    'Native theater cancels pending retries on pause, episode change and exit',
    (tester) async {
      final opens = <String>[];
      final retrying = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '正在重新加载',
      );
      Future<void> waitForRetry() async {
        final clock = Stopwatch()..start();
        while (retrying.evaluate().isEmpty) {
          if (clock.elapsed > const Duration(seconds: 6)) {
            fail('Missing retry status after $opens');
          }
          await tester.pump(const Duration(milliseconds: 25));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Theater(
            library: Library(_TestPreferences()),
            drama: const Drama(
              id: 'cancel',
              title: '重试',
              tags: [],
              episodes: [
                Episode(id: '11111', title: '第一集', url: ''),
                Episode(id: '22222', title: '第二集', url: ''),
              ],
            ),
            initial: 0,
            openCenc: (episode, _, _) async {
              opens.add(episode.id);
              throw const SocketException('Temporary connection failure');
            },
          ),
        ),
      );
      await waitForRetry();
      await tester.tap(find.byKey(const ValueKey('center-playback')));
      await tester.pump(const Duration(milliseconds: 1250));
      expect(opens, ['11111']);
      expect(find.text('播放失败，重试'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('center-playback')));
      await waitForRetry();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      try {
        // No frames are scheduled while hidden. Let the retry deadline pass.
        await Future<void>.delayed(const Duration(milliseconds: 1250));
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pump();
      expect(opens, ['11111', '11111']);
      expect(retrying, findsNothing);
      expect(find.text('播放失败，重试'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('center-playback')));
      await waitForRetry();
      await tester.sendPlaybackKey(LogicalKeyboardKey.arrowDown);
      final clock = Stopwatch()..start();
      while (opens.last != '22222') {
        if (clock.elapsed > const Duration(seconds: 5)) {
          fail('Episode selection did not replace the pending retry');
        }
        await tester.pump(const Duration(milliseconds: 25));
      }
      await waitForRetry();
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      await _unmountPlayer(tester, player);
      await tester.pump(const Duration(milliseconds: 1250));
      expect(opens, ['11111', '11111', '11111', '22222']);
    },
  );
  if (const bool.fromEnvironment('SABLEEN_VERIFY_PUBLISHER_STREAM')) {
    for (final catalogId in ['7706512650816982040', '7701935931787316286']) {
      testWidgets(
        'Guest plays past ten seconds and continues into episode two on FlickReels $catalogId',
        (tester) async {
          final disk = _TestPreferences();
          addTearDown(() => disk.clear(allowList: disk.keys));
          final library = Library(disk);
          await library.restore();
          final original = library.byId[catalogId]!;
          final source = (await PublisherSource.sources).singleWhere(
            (entry) => entry.catalogId == catalogId,
          );
          final drama = library.byId[source.editionId]!;
          for (final episode in drama.episodes.take(2)) {
            expect(episode.url, startsWith(source.pageBase));
          }
          await tester.pumpWidget(
            MaterialApp(
              locale: hans,
              supportedLocales: const [hans, hant],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: Home(library: library, preferences: Preferences(disk)),
            ),
          );
          await tester.pumpAndSettle();
          await _searchCatalog(tester, original.title);
          if (drama.id != original.id) {
            expect(drama.episodeCount, 103);
            expect(original.episodeCount, 102);
            expect(
              drama.publishedIds!.toSet().intersection(
                original.publishedIds!.toSet(),
              ),
              isEmpty,
            );
          }
          await _tapDramaCard(tester, drama.id);
          final opening = Stopwatch()..start();
          while (find.byType(Video).evaluate().isEmpty &&
              opening.elapsed < const Duration(seconds: 10)) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(
            tester.widget<Theater>(find.byType(Theater)).drama.id,
            drama.id,
          );
          final player = tester
              .widget<Video>(find.byType(Video))
              .controller
              .player;
          Future<void> verifyPlayback(int episode, int minimumMs) async {
            final deadline = Stopwatch()..start();
            while (deadline.elapsed < const Duration(seconds: 75)) {
              if ((player.state.duration.inMilliseconds -
                              drama.episodes[episode - 1].durationMs!)
                          .abs() <=
                      1000 &&
                  player.state.position.inMilliseconds >= minimumMs &&
                  (player.state.width ?? 0) > 0 &&
                  await (player.platform as NativePlayer).getProperty(
                        'vo-configured',
                      ) ==
                      'yes') {
                debugPrint(
                  'FlickReels ${drama.id} episode $episode at ${player.state.position} '
                  'of ${player.state.duration}, ${player.state.width}x${player.state.height}, '
                  'hwdec=${await (player.platform as NativePlayer).getProperty('hwdec-current')}',
                );
                return;
              }
              await tester.pump(const Duration(milliseconds: 400));
            }
            final native = player.platform as NativePlayer;
            fail(
              'Episode $episode at ${player.state.position} of ${player.state.duration}; '
              'lifecycle ${binding.lifecycleState}, playing ${player.state.playing}, '
              'pause ${await native.getProperty('pause')}, cache pause ${await native.getProperty('paused-for-cache')}, '
              'buffer ${await native.getProperty('demuxer-cache-duration')}, '
              'video output ${await native.getProperty('vo-configured')}',
            );
          }

          await verifyPlayback(1, 1);
          final first = Uri.parse(player.state.playlist.medias.single.uri);
          debugPrint(
            'FlickReels ${drama.id} startupMs=${opening.elapsedMilliseconds}',
          );
          expect(first.host, '127.0.0.1');
          expect(first.pathSegments.last, 'stream.m3u8');
          await verifyPlayback(1, 12000);
          const staged = bool.fromEnvironment('SABLEEN_VERIFY_PREFETCH');
          if (staged) {
            final midpoint = player.state.duration * .51;
            await player.seek(midpoint);
            await verifyPlayback(1, midpoint.inMilliseconds + 12000);
          }
          final target = player.state.duration - const Duration(seconds: 4);
          await player.seek(target);
          await verifyPlayback(1, target.inMilliseconds);
          await verifyPlayback(2, 6000);
          if (staged) {
            final playing = Uri.parse(player.state.playlist.medias.single.uri);
            expect(playing.host, '127.0.0.1');
            expect(playing.pathSegments.last, 'index.m3u8');
          }
          await _unmountPlayer(tester, player);
          await library.pendingWrites;
          expect(
            library.latest(drama.id, drama.publishedIds![1])?.durationMs,
            closeTo(drama.episodes[1].durationMs!, 1000),
          );
          final directory = await Directory.systemTemp.createTemp(
            'sableen-publisher-download-',
          );
          addTearDown(() => directory.delete(recursive: true));
          final queue = DownloadQueue(directory: () async => directory);
          final second = drama.episodes[1];
          queue.add(drama.title, second);
          final job = queue.jobs[second.sha256]!;
          final downloading = Stopwatch()..start();
          while (job.busy &&
              downloading.elapsed < const Duration(seconds: 75)) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(
            job.state,
            DownloadState.saved,
            reason: '${job.received}/${second.bytes} bytes. ${job.error}',
          );
          final restored = DownloadQueue(
            directory: () async => directory,
            route: (_) => throw StateError('Offline'),
          );
          await restored.restore([drama]);
          final path = await restored.localPath(second);
          expect(path, endsWith('.ts'));
          expect(await File(path!).length(), second.bytes);
          final paths = await Future.wait([
            restored.playbackPath(second),
            restored.playbackPath(second),
          ]);
          final manifest = File('$path.m3u8');
          expect(
            paths,
            everyElement(Platform.isAndroid ? manifest.path : path),
          );
          if (Platform.isAndroid) {
            final lines = await manifest.readAsLines();
            final segments = lines.where((s) => !s.startsWith('#')).toList();
            expect(segments.length, greaterThan(1));
            expect(segments, everyElement('${second.sha256}.ts'));
            expect(lines.last, '#EXT-X-ENDLIST');
          }
          await _playRestoredFile(tester, paths.first!, second.durationMs!);
          debugPrint(
            'FlickReels ${drama.id} verified ${job.received} bytes offline',
          );
          await restored.remove(restored.jobs[second.sha256]!);
          expect(await File(path).exists(), isFalse);
          expect(await manifest.exists(), isFalse);
          expect(await restored.playbackPath(second), isNull);
        },
        timeout: const Timeout(Duration(minutes: 4)),
      );
    }
  }
  _registerPublicPlayback();
}

const _hongguoDeviceSuite = bool.fromEnvironment(
  'SABLEEN_HONGGUO_DEVICE_SUITE',
);

void _registerRandomHongguo(IntegrationTestWidgetsFlutterBinding binding) {
  if (_hongguoDeviceSuite) {
    testWidgets('For You balances the real offline catalog across refreshes', (
      tester,
    ) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      addTearDown(library.dispose);
      await library.restore();
      final lengths = <int>[];
      String? lastLead;
      for (var i = 0; i < 10; i++) {
        final picks = await library.ranked(refresh: i > 0);
        lengths.add(picks.length);
        expect(picks.length, greaterThanOrEqualTo(5));
        expect(picks.length % 5, 0);
        expect(picks.map((d) => d.id).toSet(), hasLength(picks.length));
        final series = picks.map(ViewingInterests.seriesKey).toSet();
        expect(series, hasLength(picks.length));
        expect(series.first, isNot(lastLead));
        lastLead = series.first;
        for (var j = 0; j < picks.length; j += 5) {
          final group = picks
              .skip(j)
              .take(5)
              .map((d) => library.publishers[d.id]);
          expect(group.where((p) => p == Publisher.comic), hasLength(4));
          expect(group.where((p) => p == Publisher.hongguo), hasLength(1));
        }
      }
      for (final channel in Publisher.values) {
        final full = library.dramas.where(
          (d) => library.publishers[d.id] == channel,
        );
        expect(await library.ranked(publisher: channel), unorderedEquals(full));
      }
      final ids = library.dramas.fold(0, (n, d) => n + d.episodes.length);
      final files = library.dramas.fold(0, (n, d) => n + d.catalogFiles.length);
      expect(
        files,
        lessThan(ids),
        reason: 'On-demand episodes were materialized',
      );
      debugPrint('Hongguo For You counts=$lengths episodes=$ids stored=$files');
    });

    testWidgets('Eviction restores the bundled edition in both catalogs', (
      tester,
    ) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = _BundledCatalogLibrary(disk);
      addTearDown(library.dispose);
      await library.restore();
      final bundled = library.dramas.first;
      final replacement = Drama(
        id: bundled.id,
        title: bundled.title,
        tags: bundled.tags,
        episodes: bundled.episodes.take(1).toList(),
      );
      library.adopt(replacement);
      expect(library.dramas.first, same(replacement));
      expect(
        library.downloadCatalog.where((d) => identical(d, replacement)),
        hasLength(1),
      );
      for (final title in library.dramas.skip(1).take(maxCachedSeries)) {
        library.adopt(title);
      }
      expect(library.byId[bundled.id], same(bundled));
      expect(library.dramas.first, same(bundled));
      expect(
        library.downloadCatalog.where((d) => identical(d, bundled)),
        hasLength(1),
      );
      expect(
        library.downloadCatalog.any((d) => identical(d, replacement)),
        isFalse,
      );
      await library.clearCache();
    });
  }
  if (_hongguoDeviceSuite ||
      const bool.fromEnvironment('SABLEEN_VERIFY_RANDOM_HONGGUO_CHARTS')) {
    testWidgets('Random Hongguo online chart premieres decode', (tester) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      addTearDown(library.dispose);
      await library.restore();
      expect(await library.refreshCharts(), isTrue);
      for (final channel in Publisher.values) {
        final titles =
            library.catalog
                .where(
                  (title) =>
                      library.publishers[title.id] == channel &&
                      library.isOnlineTitle(title.id) &&
                      title.episodes.isEmpty,
                )
                .toList()
              ..shuffle(Random.secure());
        expect(titles, isNotEmpty);
        final selected = titles.first;
        final clock = Stopwatch()..start();
        debugPrint(
          'Hongguo chart ${channel.name} ${selected.title} (${selected.id})',
        );
        final title = await library.loadForPlayback(selected);
        final first = title.boundaryEpisode(first: true);
        expect(first, isNotNull);
        final file = title.episodes[first!];
        expect(file.url, isEmpty);
        PlaybackSource? resolved;
        await tester.pumpWidget(
          MaterialApp(
            home: Theater(
              library: library,
              drama: title,
              initial: first,
              openCenc: (episode, local, request) async {
                final source = await prepareCencPlayback(
                  episode,
                  local,
                  request,
                );
                if (file.id == episode.id && !request.prefetch) {
                  resolved = source;
                }
                return source;
              },
            ),
          ),
        );
        Duration? startup;
        final player = tester
            .widget<Video>(find.byType(Video))
            .controller
            .player;
        while (clock.elapsed < const Duration(seconds: 55)) {
          await tester.pump(const Duration(milliseconds: 100));
          if (find.text('播放失败，重试').evaluate().isNotEmpty) {
            break;
          }
          final state = player.state;
          if (state.playing &&
              !state.buffering &&
              (state.width ?? 0) > 0 &&
              (state.height ?? 0) > 0 &&
              state.position > Duration.zero &&
              await (player.platform as NativePlayer).getProperty(
                    'vo-configured',
                  ) ==
                  'yes') {
            startup ??= clock.elapsed;
            if (state.position >= const Duration(seconds: 12)) break;
          }
        }
        final state = player.state;
        final result =
            'Hongguo chart ${channel.name} ${title.title} public=${resolved?.publicVideo} '
            'startupMs=${startup?.inMilliseconds} positionMs=${state.position.inMilliseconds} '
            'durationMs=${state.duration.inMilliseconds} publishedMs=${resolved?.publishedMs}';
        debugPrint(result);
        await _unmountPlayer(tester, player);
        await library.pendingWrites;
        expect(resolved?.publicVideo, isTrue, reason: result);
        expect(startup, isNotNull, reason: result);
        expect(
          state.position,
          greaterThanOrEqualTo(const Duration(seconds: 12)),
          reason: result,
        );
        expect(
          file.isPublishedCut(
            state.duration.inMilliseconds,
            publishedMs: resolved?.publishedMs,
          ),
          isTrue,
          reason: result,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
  if (_hongguoDeviceSuite ||
      const bool.fromEnvironment('SABLEEN_VERIFY_RANDOM_HONGGUO_PAGES')) {
    testWidgets(
      'Random Hongguo official episode pages match the selected episode',
      (tester) async {
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = _BundledCatalogLibrary(disk);
        addTearDown(library.dispose);
        await library.restore();
        final random = Random.secure();
        for (final channel in Publisher.values) {
          final candidates = library.dramas
              .where(
                (title) =>
                    library.publishers[title.id] == channel &&
                    title.episodes.firstOrNull?.hasHongguoPublicVideo == true &&
                    title.episodes.length >= 3 &&
                    title.episodes
                        .take(3)
                        .skip(1)
                        .every((e) => e.needsHongguoAppStream),
              )
              .toList();
          final title = candidates[random.nextInt(candidates.length)];
          final file = title.episodes[1 + random.nextInt(2)];
          final publication = title.publicationOf(file)!;
          final pages = <Uri>[];
          final source = await hongguoPublicPages.find(
            file.id,
            PlaybackRequest(
              () => true,
              publication: publication,
              onEpisodePage: pages.add,
            ),
            systemMediaRoute,
          );
          debugPrint(
            'Hongguo website ${channel.name} ${title.title} ep=${publication.number} matched=${pages.length == 1} publicMP4=${source != null}',
          );
          final page = pages.single;
          expect(page.origin, 'https://hongguoduanju.com');
          expect(page.pathSegments, [
            'player',
            title.id,
            matches(r'^v1_[\w-]{8,128}$'),
          ]);
          expect(page.hasFragment || page.hasQuery, isFalse);
        }
      },
    );
  }
  if (_hongguoDeviceSuite ||
      const bool.fromEnvironment('SABLEEN_VERIFY_RANDOM_HONGGUO_EPISODES')) {
    for (final channel in Publisher.values) {
      testWidgets('Random Hongguo ${channel.name} later episodes decode', (
        tester,
      ) async {
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = _BundledCatalogLibrary(disk);
        addTearDown(library.dispose);
        await library.restore();
        final random = Random.secure();
        final titles =
            library.dramas
                .where(
                  (title) =>
                      library.publishers[title.id] == channel &&
                      title.episodes.firstOrNull?.hasHongguoPublicVideo ==
                          true &&
                      title.episodes
                          .skip(1)
                          .any((e) => e.needsHongguoAppStream),
                )
                .toList()
              ..shuffle(random);
        expect(titles.length, greaterThanOrEqualTo(2));
        final failures = <String>[];
        for (final title in titles.take(2)) {
          final indices = [
            for (final (i, file) in title.episodes.indexed)
              if (i > 0 && file.needsHongguoAppStream) i,
          ];
          final index = indices[random.nextInt(indices.length)];
          final target = title.episodes[index];
          final publication = title.publicationOf(target)!;
          expect(publication.number, greaterThan(1));
          final clock = Stopwatch()..start();
          final attempts = <String>[];
          final sessions = <Uri, PlaybackSource>{};
          final requested = <int>[];
          await tester.pumpWidget(
            MaterialApp(
              home: Theater(
                drama: title,
                initial: index,
                library: library,
                openCenc: (file, local, request) async {
                  if (file.id != target.id) {
                    return prepareCencPlayback(file, local, request);
                  }
                  try {
                    requested.add(request.shortEdge);
                    final source = await prepareCencPlayback(
                      file,
                      local,
                      request,
                    );
                    if (source != null) {
                      sessions[Uri.parse(source.url)] = source;
                    }
                    attempts.add('ready ${source?.selected}p');
                    return source;
                  } catch (error) {
                    final status = RegExp(
                      r'^(?:publisher range HTTP |Hongguo playback HTTP |playback service code )-?\d+$',
                    );
                    attempts.add(
                      error is String && hongguoCooldown(error) != null
                          ? error
                          : error is String && isHongguoIdentityLimited(error)
                          ? error.split(':').first
                          : isPlaybackSourceUnavailable(error)
                          ? 'unavailable'
                          : error is String && status.hasMatch(error)
                          ? error
                          : error.runtimeType.toString(),
                    );
                    rethrow;
                  }
                },
              ),
            ),
          );
          Duration? startup;
          bool decoded = false;
          while (clock.elapsed < const Duration(seconds: 175)) {
            await tester.pump(const Duration(milliseconds: 100));
            if (find.text('播放失败，重试').evaluate().isNotEmpty) break;
            final player = tester
                .widget<Video>(find.byType(Video))
                .controller
                .player;
            final state = player.state;
            if (!state.playing ||
                state.buffering ||
                state.position <= Duration.zero ||
                (state.width ?? 0) <= 0 ||
                (state.height ?? 0) <= 0 ||
                await (player.platform as NativePlayer).getProperty(
                      'vo-configured',
                    ) !=
                    'yes') {
              continue;
            }
            startup ??= clock.elapsed;
            final selected =
                sessions[Uri.tryParse(state.playlist.medias.single.uri)]
                    ?.selected;
            if (state.position >= const Duration(seconds: 12) &&
                selected != null &&
                (selected == 0 ||
                    min(state.width!, state.height!) == selected)) {
              decoded = true;
              break;
            }
          }
          final player = tester
              .widget<Video>(find.byType(Video))
              .controller
              .player;
          final budget = await (player.platform as NativePlayer).getProperty(
            'demuxer-max-bytes',
          );
          if (decoded) {
            final source =
                sessions[Uri.parse(player.state.playlist.medias.single.uri)]!;
            expect(
              budget,
              '${playbackBufferBytes(source.bytes, source.publishedMs, recovering: requested.length > 1)}',
            );
          }
          final result =
              'Hongguo ${channel.name} ${title.title} ep=${publication.number} '
              'demuxBytes=$budget startupMs=${startup?.inMilliseconds} positionMs=${player.state.position.inMilliseconds} '
              'bufferMs=${player.state.buffer.inMilliseconds} requested=$requested attempts=$attempts '
              'size=${player.state.width}x${player.state.height} decoded=$decoded '
              'durationMs=${player.state.duration.inMilliseconds} drama=${title.id} episode=${target.id}';
          debugPrint(result);
          await _unmountPlayer(tester, player);
          for (final uri in sessions.keys.where(
            (uri) => uri.host == '127.0.0.1',
          )) {
            expect(await _loopbackStatus(uri), 404);
          }
          await library.pendingWrites;
          if (!decoded || requested.firstOrNull != 540) failures.add(result);
        }
        expect(failures, isEmpty);
      }, timeout: const Timeout(Duration(minutes: 7)));
    }
  }
  if (const bool.fromEnvironment('SABLEEN_VERIFY_RANDOM_HONGGUO')) {
    for (final publisher in Publisher.values) {
      testWidgets('Random Hongguo ${publisher.name} premieres decode', (
        tester,
      ) async {
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = _BundledCatalogLibrary(disk);
        addTearDown(library.dispose);
        await library.restore();
        final candidates = library.dramas.where((title) {
          if (library.publishers[title.id] != publisher ||
              library.editionsFor(title).length != 1) {
            return false;
          }
          final first = title.episodes.firstOrNull;
          return first?.id == title.publishedIds?.firstOrNull &&
              first?.hasHongguoPublicVideo == true;
        }).toList()..shuffle(Random.secure());
        expect(candidates.length, greaterThanOrEqualTo(3));
        for (final (sample, title) in candidates.take(3).indexed) {
          final first = title.episodes.first;
          library.dramas = [title];
          final opening = Stopwatch();
          if (sample == 0) opening.start();
          await tester.pumpWidget(
            MaterialApp(
              locale: hans,
              supportedLocales: const [hans, hant],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: Home(
                library: library,
                preferences: Preferences(disk),
                autoPlayRecommendations: sample == 0,
              ),
            ),
          );
          if (sample != 0) {
            await tester.pumpAndSettle();
            await tester.scrollUntilVisible(
              _dramaCard(title.id),
              240,
              scrollable: find.byType(Scrollable).first,
            );
            opening.start();
            await _tapDramaCard(tester, title.id);
          }
          Player? player;
          Duration? startedAt;
          while (opening.elapsed < const Duration(seconds: 45)) {
            await tester.pump(const Duration(milliseconds: 80));
            final view = tester
                .widgetList<Video>(find.byType(Video))
                .firstOrNull;
            if (view == null) continue;
            player = view.controller.player;
            final state = player.state;
            if (!state.buffering &&
                state.position > Duration.zero &&
                (state.width ?? 0) > 0 &&
                (state.height ?? 0) > 0 &&
                await (player.platform as NativePlayer).getProperty(
                      'vo-configured',
                    ) ==
                    'yes') {
              startedAt ??= opening.elapsed;
              final preview = !first.isPublishedCut(
                state.duration.inMilliseconds,
              );
              if (state.position >= Duration(seconds: preview ? 3 : 12)) break;
            }
          }
          expect(
            startedAt,
            isNotNull,
            reason:
                '${title.id}: lifecycle=${binding.lifecycleState}, '
                'size=${player?.state.width}×${player?.state.height}, '
                'duration=${player?.state.duration}, position=${player?.state.position}, '
                'playing=${player?.state.playing}, buffering=${player?.state.buffering}',
          );
          final active = player!;
          final duration = active.state.duration.inMilliseconds;
          final preview = !first.isPublishedCut(duration);
          expect(duration, greaterThan(0));
          expect(
            active.state.position,
            greaterThanOrEqualTo(Duration(seconds: preview ? 3 : 12)),
            reason:
                '${title.title} (${title.id}), durationMs=$duration, '
                'publishedMs=${first.listedMs}, startupMs=${startedAt!.inMilliseconds}',
          );
          expect(active.state.playlist.medias.single.uri, Media(first.url).uri);
          expect(
            tester.widget<Theater>(find.byType(Theater)).drama.id,
            title.id,
          );
          debugPrint(
            'Hongguo ${publisher.name} ${title.title} (${title.id}) '
            '${active.state.width}×${active.state.height} '
            'startupMs=${startedAt.inMilliseconds} playbackMs=${active.state.position.inMilliseconds} '
            'durationMs=$duration publishedMs=${first.listedMs} ${preview ? 'preview' : 'full'}',
          );
          await _unmountPlayer(tester, active);
          await library.pendingWrites;
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }
  if (_hongguoDeviceSuite ||
      const bool.fromEnvironment('SABLEEN_VERIFY_FAST_HONGGUO_SWIPE')) {
    testWidgets('Random Hongguo premieres play after consecutive swipes', (
      tester,
    ) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = _BundledCatalogLibrary(disk);
      addTearDown(library.dispose);
      await library.restore();
      final random = Random.secure();
      library.dramas = [
        for (final publisher in Publisher.values)
          ...(library.dramas
                  .where(
                    (title) =>
                        library.publishers[title.id] == publisher &&
                        library.editionsFor(title).length == 1 &&
                        title.episodes.firstOrNull?.hasHongguoPublicVideo ==
                            true,
                  )
                  .toList()
                ..shuffle(random))
              .take(3),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Home(
            library: library,
            preferences: Preferences(disk),
            autoPlayRecommendations: true,
          ),
        ),
      );
      Future<void> waitFor(bool Function() ready, String reason) async {
        final clock = Stopwatch()..start();
        while (!ready()) {
          if (clock.elapsed > const Duration(seconds: 40)) fail(reason);
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await waitFor(
        () => find.byType(Video).evaluate().isNotEmpty,
        'No premiere player',
      );
      final theater = tester.widget<Theater>(find.byType(Theater));
      final deck = theater.recommendations!;
      final player = tester.widget<Video>(find.byType(Video)).controller.player;
      final first = deck.after(theater.drama)!;
      final second = deck.after(first.season)!;
      final third = deck.after(second.season)!;
      final firstFile = theater.drama.episodes[theater.initial];
      await waitFor(
        () =>
            player.state.playlist.medias.firstOrNull?.uri ==
                Media(firstFile.url).uri &&
            player.state.position >= const Duration(seconds: 7),
        'Initial premiere did not play',
      );
      Future<String> swipeTo(EpisodeChoice target, double dy) async {
        final old = player.state.playlist.medias.single.uri;
        final file = target.season.episodes[target.index];
        final elapsed = Stopwatch()..start();
        await tester.drag(
          find.byKey(const ValueKey('center-playback')),
          Offset(0, dy),
        );
        await waitFor(() {
          final state = player.state;
          final opened = state.playlist.medias.firstOrNull?.uri;
          return opened != null &&
              opened != old &&
              (opened == Media(file.url).uri ||
                  Uri.parse(opened).host == '127.0.0.1') &&
              (state.width ?? 0) > 0 &&
              !state.buffering &&
              state.position >= const Duration(milliseconds: 250);
        }, '${target.season.title} did not play after the swipe');
        final opened = player.state.playlist.medias.single.uri;
        final prefetched = Uri.parse(opened).host == '127.0.0.1';
        debugPrint(
          'Hongguo swipe ${dy < 0 ? 'forward' : 'back'} ${target.season.title}: '
          '${elapsed.elapsedMilliseconds} ms, prefetched=$prefetched',
        );
        return opened;
      }

      final opened = [
        for (final target in [first, second, third])
          await swipeTo(target, -220),
      ];
      expect(
        opened.where((url) => Uri.parse(url).host == '127.0.0.1').length,
        greaterThanOrEqualTo(2),
        reason: 'Consecutive swipes did not reuse enough prepared sessions',
      );
      final back = await swipeTo(second, 220);
      if (Uri.parse(opened[1]).host == '127.0.0.1') {
        expect(back, opened[1], reason: 'The previous session was replaced');
      }
      final forward = await swipeTo(third, -220);
      if (back == opened[1] && Uri.parse(opened[2]).host == '127.0.0.1') {
        expect(
          forward,
          opened[2],
          reason: 'Returning reopened the next session',
        );
      }
      if (Uri.parse(opened[0]).host == '127.0.0.1') {
        expect(await _loopbackStatus(Uri.parse(opened[0])), 404);
      }
      binding.handleMemoryPressure();
      await tester.pump(const Duration(milliseconds: 250));
      if (Uri.parse(back).host == '127.0.0.1') {
        expect(await _loopbackStatus(Uri.parse(back)), 404);
      }
      if (Uri.parse(forward).host == '127.0.0.1') {
        expect(await _loopbackStatus(Uri.parse(forward)), 200);
      }
      var rebuffers = 0;
      final buffering = player.stream.buffering
          .where((waiting) => waiting)
          .listen((_) {
            rebuffers++;
          });
      final followThrough = player.state.position + const Duration(seconds: 3);
      try {
        await waitFor(
          () =>
              player.state.position >= followThrough && !player.state.buffering,
          'Playback stalled after the final swipe',
        );
      } finally {
        await buffering.cancel();
      }
      debugPrint(
        'Hongguo playback after final swipe and memory pressure: 3 s, rebuffers=$rebuffers',
      );
      await _unmountPlayer(tester, player);
      for (final uri in {
        ...opened,
        back,
        forward,
      }.map(Uri.parse).where((u) => u.host == '127.0.0.1')) {
        expect(await _loopbackStatus(uri), 404);
      }
      await library.pendingWrites;
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}

void _registerPublicPlayback() {
  const hash = String.fromEnvironment('SABLEEN_PUBLIC_PROBE_SHA256');
  if (hash.isNotEmpty) {
    testWidgets(
      'Public preview decodes, seeks and reaches EOF in the native player',
      (tester) async {
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = Library(disk);
        await library.restore();
        final drama = library.dramas.singleWhere(
          (d) => d.episodes.any((e) => e.sha256 == hash),
        );
        final record = drama.episodes.singleWhere((e) => e.sha256 == hash);
        expect(record.isPreview, isTrue);
        await tester.pumpWidget(
          MaterialApp(
            locale: hans,
            supportedLocales: const [hans, hant],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Home(library: library, preferences: Preferences(disk)),
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          _dramaCard(drama.id),
          240,
          scrollable: find.byType(Scrollable).first,
        );
        await _tapDramaCard(tester, drama.id);
        await tester.pumpAndSettle();
        if (find.byType(Theater).evaluate().isNotEmpty) {
          await tester.tap(find.byTooltip('选集'));
          await tester.pumpAndSettle();
        }
        final preview = find.text('播放片段');
        expect(preview, findsOneWidget);
        await tester.tap(preview);
        final opening = Stopwatch()..start();
        while (find.byType(Video).evaluate().isEmpty &&
            opening.elapsed < const Duration(seconds: 10)) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final viewport = tester.getSize(find.byType(Video));
        expect(viewport.width / viewport.height, closeTo(9 / 16, .001));
        var player = tester.widget<Video>(find.byType(Video)).controller.player;
        Future<void> verifyOutput() async {
          if (!Platform.isAndroid) return;
          final native = player.platform as NativePlayer;
          final elapsed = Stopwatch()..start();
          while (!player.state.completed &&
              elapsed.elapsed < const Duration(seconds: 8)) {
            if (await native.getProperty('vo-configured') == 'yes') return;
            await tester.pump(const Duration(milliseconds: 80));
          }
          fail('Android video output was never configured during playback');
        }

        Future<void> until(String label, bool Function() condition) async {
          final elapsed = Stopwatch()..start();
          while (!condition()) {
            if (elapsed.elapsed > const Duration(seconds: 45)) {
              fail(
                '$label at ${player.state.position} of ${player.state.duration}, width ${player.state.width}',
              );
            }
            await tester.pump(const Duration(milliseconds: 80));
          }
        }

        await until(
          'First decoded frame',
          () =>
              (player.state.width ?? 0) > 0 &&
              player.state.position.inMilliseconds >= 1500,
        );
        expect(
          player.state.duration.inMilliseconds,
          closeTo(record.durationMs!, 250),
        );
        expect(player.state.playlist.medias.single.uri, Media(record.url).uri);
        await verifyOutput();
        await tester.sendPlaybackKey(LogicalKeyboardKey.space);
        await until(
          'Seek control visible',
          () =>
              !player.state.playing &&
              find.byType(Slider).evaluate().isNotEmpty,
        );
        final target = player.state.duration.inMilliseconds ~/ 2;
        tester.widget<Slider>(find.byType(Slider)).onChangeEnd!(
          target.toDouble(),
        );
        await until(
          'Paused seek',
          () => (player.state.position.inMilliseconds - target).abs() < 550,
        );
        await until(
          'Saved seek',
          () => library.latest(drama.id, record.id)?.positionMs == target,
        );
        await library.pendingWrites;
        final paused = Library(disk);
        await paused.restore();
        expect(paused.latest(drama.id, record.id)?.positionMs, target);
        Navigator.of(tester.element(find.byType(Theater))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.history_outlined));
        await tester.pumpAndSettle();
        await _tapDramaCard(tester, drama.id);
        await until(
          'History reopened the player',
          () => find.byType(Video).evaluate().isNotEmpty,
        );
        player = tester.widget<Video>(find.byType(Video)).controller.player;
        await until(
          'Resumed video dimensions',
          () =>
              (player.state.width ?? 0) > 0 &&
              player.state.position.inMilliseconds > 0,
        );
        final resumed = Stopwatch()..start();
        await until(
          'Restored seek',
          () => player.state.position.inMilliseconds >= target - 550,
        );
        expect(
          player.state.position.inMilliseconds - resumed.elapsedMilliseconds,
          closeTo(target, 1100),
        );
        await verifyOutput();
        await until(
          'Post-seek playback',
          () => player.state.position.inMilliseconds >= target + 500,
        );
        await until('End of preview', () => player.state.completed);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await library.pendingWrites;
        final restored = Library(disk);
        await restored.restore();
        expect(restored.latest(drama.id, record.id)?.completed, isTrue);
        expect(restored.latestPlayable(restored.byId[drama.id]!), isNull);
        final folder = await Directory.systemTemp.createTemp(
          'sableen-public-download-',
        );
        final queue = DownloadQueue(directory: () async => folder);
        addTearDown(() => folder.delete(recursive: true));
        queue.add(drama.title, record);
        final job = queue.jobs[hash]!;
        await until(
          'Download completion',
          () => !job.busy && job.state != DownloadState.queued,
        );
        expect(job.state, DownloadState.saved, reason: job.error);
        final copy = await queue.localPath(record);
        expect(copy, isNotNull);
        expect(await File(copy!).length(), record.bytes);
      },
    );
  }
  testWidgets(
    'A title without full episodes shows the published list without opening a video',
    (tester) async {
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await library.restore();
      final unavailable = library.dramas
          .where((d) => library.guestEdition(d).startingIndex() == null)
          .firstOrNull;
      await tester.pumpWidget(
        MaterialApp(
          locale: hans,
          supportedLocales: const [hans, hant],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Home(library: library, preferences: Preferences(disk)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Home), findsOneWidget);
      expect(library.publishers.values.toSet(), Publisher.values.toSet());
      if (unavailable == null) {
        markTestSkipped('Every bundled title has a native playback entry');
        return;
      }
      await _searchCatalog(tester, unavailable.title);
      await _tapDramaCard(tester, unavailable.id);
      await tester.pumpAndSettle();
      expect(find.text('全 ${unavailable.episodeCount} 集'), findsOneWidget);
      expect(find.text('官网观看'), findsNothing);
      final missing = unavailable.publishedIds!.indexWhere(
        (id) => unavailable.episodes.every((e) => e.id != id),
      );
      final tile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, '第${missing + 1}集'),
      );
      expect(tile.enabled, isFalse);
      expect(tile.selected, isFalse);
      expect(find.text('本集暂不可播'), findsWidgets);
      expect(find.byType(Theater), findsNothing);
      expect(find.byType(Video), findsNothing);
      expect(library.history, isEmpty);

      final entry = Progress(
        drama: unavailable.id,
        episode: unavailable.publishedIds!.first,
        positionMs: 4000,
        durationMs: 10000,
        watchedMs: 4000,
        updated: 1_700_000_000,
        completed: false,
      );
      library.record(entry);
      await library.pendingWrites;
      final restored = Library(disk);
      await restored.restore();
      expect(restored.latest(unavailable.id), entry);
      expect(restored.latestPlayable(unavailable), isNull);
    },
  );
  testWidgets('Hongguo video, center tap, visibility, seek and resume', (
    tester,
  ) async {
    if (!const bool.fromEnvironment(
      'SABLEEN_VERIFY_PLAYBACK',
      defaultValue: true,
    )) {
      markTestSkipped(
        'Publisher playback requires successful source verification',
      );
      return;
    }
    final disk = _TestPreferences();
    addTearDown(() => disk.clear(allowList: disk.keys));
    final library = Library(disk);
    await library.restore();
    final center = find.byKey(const ValueKey('center-playback'));
    Player player() =>
        tester.widget<Video>(find.byType(Video)).controller.player;
    Future<void> until(String description, bool Function() predicate) async {
      final time = Stopwatch()..start();
      while (!predicate()) {
        if (time.elapsed > const Duration(seconds: 45)) {
          fail(
            '$description: ${player().state.position}, ${player().state.duration}, playing ${player().state.playing}, buffering ${player().state.buffering}, lifecycle ${WidgetsBinding.instance.lifecycleState}',
          );
        }
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(Library source, String id) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: hans,
          supportedLocales: const [hans, hant],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: theaterTheme(Brightness.light, null, Palette.monet),
          home: Home(library: source, preferences: Preferences(disk)),
        ),
      );
      await tester.pumpAndSettle();
      final catalog = find.descendant(
        of: find.byType(NavigationBar),
        matching: find.text('剧场'),
      );
      await tester.tap(catalog);
      await tester.pumpAndSettle();
      final filter = find.widgetWithText(
        TextButton,
        source.publishers[id] == Publisher.comic ? '红果漫剧' : '红果短剧',
      );
      await tester.ensureVisible(filter);
      await tester.tap(filter);
      await tester.pumpAndSettle();
      // Revealing the chip can scroll the desktop search bar above the viewport.
      await tester.tap(catalog);
      await tester.pumpAndSettle();
      await _searchCatalog(tester, source.byId[id]!.title);
      await _tapDramaCard(tester, id);
      final deadline = Stopwatch()..start();
      while (find.byType(Video).evaluate().isEmpty &&
          deadline.elapsed < const Duration(seconds: 5)) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(
        find.byType(Video),
        findsOneWidget,
        reason: 'Card did not open ${source.byId[id]!.title}',
      );
    }

    Future<void> close() async {
      Navigator.of(tester.element(find.byType(Theater))).pop();
      await tester.pumpAndSettle();
    }

    for (final category in Publisher.values) {
      final candidates = library.dramas.where(
        (d) =>
            library.publishers[d.id] == category && d.fullEpisodes.isNotEmpty,
      );
      expect(
        candidates,
        isNotEmpty,
        reason:
            '${category.name} has no full episode for playback verification',
      );
      final id = candidates.first.id;
      await open(library, id);
      await until(
        'Missing decoded video',
        () =>
            player().state.position.inMilliseconds >= 1200 &&
            (player().state.width ?? 0) > 0,
      );
      await until(
        'Fullscreen controls did not hide',
        () => find.byType(Slider).evaluate().isEmpty,
      );
      await tester.tap(center);
      await until('Center tap failed to pause', () => !player().state.playing);
      await tester.tap(center);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await until(
        'Unfocused video stalled',
        () =>
            player().state.playing &&
            player().state.position.inMilliseconds >= 3900,
      );
      final paused = player().stream.playing.firstWhere((playing) => !playing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      // Hidden views do not schedule Flutter frames. Observe the native player
      // directly so that this check also works when no frame can be pumped.
      try {
        await paused.timeout(const Duration(seconds: 10));
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pump();
      await until(
        'Pause did not expose playback controls',
        () =>
            !player().state.playing &&
            find.byTooltip('更多播放设置').hitTestable().evaluate().isNotEmpty,
      );
      final drama = library.byId[id]!;
      final episode = drama.episodes[drama.startingIndex()!];
      final ids = drama.publishedIds!;
      await tester.tap(find.byTooltip('播放倍速'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '1.5×'));
      await until(
        'Playback rate did not change',
        () => player().state.rate == 1.5,
      );
      expect(player().state.playing, isFalse);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('选集'));
      await tester.pumpAndSettle();
      Future<void> scrollPickerToEnd() async {
        final scrollable = find.descendant(
          of: find.byType(EpisodePicker),
          matching: find.byType(Scrollable),
        );
        final position = tester
            .state<ScrollableState>(scrollable.first)
            .position;
        position.jumpTo(position.maxScrollExtent);
        await tester.pumpAndSettle();
      }

      if (ids.length > 15) {
        final first = ids.indexOf(episode.id) ~/ 15 * 15 + 1;
        final lastGroup = (ids.length - 1) ~/ 15 * 15 + 1;
        await tester.tap(
          find.text('$first–${(first + 14).clamp(1, ids.length)}'),
        );
        await tester.pumpAndSettle();
        await scrollPickerToEnd();
        await tester.tap(
          find.widgetWithText(OutlinedButton, '$lastGroup–${ids.length}'),
        );
        await tester.pumpAndSettle();
      }
      await scrollPickerToEnd();
      final last = library.byId[id]!.episodes
          .where((e) => e.id == ids.last)
          .firstOrNull;
      final lastTile = find.widgetWithText(
        ListTile,
        last?.title ?? '第${ids.length}集',
      );
      expect(tester.widget<ListTile>(lastTile).enabled, last != null);
      if (last == null) {
        expect(
          find.descendant(of: lastTile, matching: find.text('本集暂不可播')),
          findsOneWidget,
        );
      }
      Navigator.of(tester.element(lastTile)).pop();
      await tester.pumpAndSettle();
      final hadCopy = await offlinePath(episode) != null;
      final selectedFile = episode.encodings
          ?.where((file) => file.sha256 == episode.sha256)
          .firstOrNull;
      final downloadTitle = [
        library.byId[id]!.title,
        episode.title,
        if (selectedFile != null)
          '${selectedFile.width}×${selectedFile.height}',
      ].join(' · ');
      if (!hadCopy) {
        addTearDown(() async {
          final path = await offlinePath(episode);
          if (path != null) await File(path).delete();
        });
      }
      final download = find.byTooltip('离线下载').hitTestable();
      if (download.evaluate().isNotEmpty) {
        await tester.tap(download.last);
      } else {
        await tester.tap(find.byTooltip('更多播放设置').hitTestable());
        await tester.pumpAndSettle();
        await tester.tap(find.text('离线下载').hitTestable().last);
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载 ${episode.title}'));
      await until('Verified download failed', () {
        final errors = find.textContaining('下载失败');
        if (errors.evaluate().isNotEmpty) {
          fail(tester.widget<Text>(errors.first).data!);
        }
        return find.text('已保存').evaluate().isNotEmpty &&
            find
                .widgetWithText(ListTile, downloadTitle)
                .evaluate()
                .any(
                  (e) =>
                      ((e.widget as ListTile).subtitle as Text?)?.data == '已保存',
                );
      });
      Navigator.of(tester.element(find.text('下载 ${episode.title}'))).pop();
      await tester.pumpAndSettle();
      final slider = tester.widget<Slider>(find.byType(Slider));
      final target = (slider.max * .65).round();
      slider.onChangeEnd!(target.toDouble());
      await until(
        'Seek failed',
        () => (player().state.position.inMilliseconds - target).abs() < 600,
      );
      // Resume long enough to persist real post-seek evidence.
      await tester.tap(center);
      await until(
        'Post-seek playback stalled',
        () => player().state.position.inMilliseconds >= target + 500,
      );
      await close();
      await library.pendingWrites;
      final restored = Library(disk);
      await restored.restore();
      final progress = restored.latest(id)!;
      expect(progress.positionMs, greaterThanOrEqualTo(target));
      expect(progress.watchedMs, inExclusiveRange(0, target));
      await open(restored, id);
      await until(
        'Missing restored frame',
        () => player().state.position.inMilliseconds > 0,
      );
      final firstPosition = player().state.position.inMilliseconds;
      expect(
        player().state.playlist.medias.single.uri,
        Media(await playbackUrl(episode)).uri,
      );
      expect(
        firstPosition,
        closeTo(progress.positionMs, 900),
        reason: 'First position after restoring ${progress.positionMs} ms',
      );
      final resumeStart = progress.positionMs;
      await until(
        'Resume failed',
        () => player().state.position.inMilliseconds >= resumeStart + 500,
      );
      await close();
      await restored.pendingWrites;
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
