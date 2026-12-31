part of 'playback_test.dart';

extension on WidgetTester {
  // Flutter's automatic physical key lookup uses debugName, which is stripped
  // in profile builds. Supply the hardware key for both down and up events.
  Future<bool> sendPlaybackKey(LogicalKeyboardKey key) => sendKeyEvent(
    key,
    physicalKey: switch (key) {
      LogicalKeyboardKey.space => PhysicalKeyboardKey.space,
      LogicalKeyboardKey.keyC => PhysicalKeyboardKey.keyC,
      LogicalKeyboardKey.keyK => PhysicalKeyboardKey.keyK,
      LogicalKeyboardKey.arrowDown => PhysicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp => PhysicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowLeft => PhysicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight => PhysicalKeyboardKey.arrowRight,
      _ => throw ArgumentError.value(key),
    },
  );
}

// Tests that mount Theater directly skip Home's fullscreen transition.
Future<void> _enterMobileTheater() async {
  if (!Platform.isAndroid && !Platform.isIOS) return;
  addTearDown(() => setTheaterFullscreen(false));
  await setTheaterFullscreen(true);
}

// The video controller releases its surface asynchronously after unmounting.
// Wait for its registered callback before measuring or opening another player.
Future<void> _unmountPlayer(WidgetTester tester, Player player) async {
  final platform = player.platform!;
  await platform.videoControllerCompleter.future.timeout(
    const Duration(seconds: 8),
  );
  final released = Completer<void>();
  platform.release.add(() async => released.complete());
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  await released.future.timeout(const Duration(seconds: 5));
}

// Optional native checks. Each session is opened by the real Rust bridge.
// SABLEEN_CENC_TEST_FILE is the one-second repository fixture. The portrait
// pair uses the same fixture key and 25-second 720p and 360p test patterns.
void _registerPlaybackChecks() {
  if (const bool.fromEnvironment('SABLEEN_VERIFY_PUBLISHER_AUTOPLAY')) {
    testWidgets('Autoplay follows each public publisher run in order', (
      tester,
    ) async {
      const editionId = String.fromEnvironment('SABLEEN_PUBLISHER_EDITION');
      const fullRun = bool.fromEnvironment('SABLEEN_PUBLISHER_FULL_RUN');
      final disk = _TestPreferences();
      addTearDown(() => disk.clear(allowList: disk.keys));
      final library = Library(disk);
      await library.restore();
      await _enterMobileTheater();
      final sources = (await PublisherSource.sources)
          .where((source) => editionId.isEmpty || source.editionId == editionId)
          .toList();
      expect(sources, isNotEmpty);
      final catalog = <Drama>[];
      for (final source in sources) {
        final edition = library.byId[source.editionId]!;
        final clips = edition.episodes
            .takeWhile(
              (episode) =>
                  episode.isFullLength &&
                  episode.url.startsWith(source.pageBase),
            )
            .toList();
        expect(clips.length, greaterThan(1));
        expect(
          clips.map((clip) => clip.id),
          edition.publishedIds!.take(clips.length),
        );
        if (fullRun) {
          expect(clips.length, greaterThanOrEqualTo(80));
          expect(
            clips.length,
            edition.episodeCount ?? edition.publishedIds!.length,
            reason: '${edition.id} is missing verified full-length episodes',
          );
        }
        catalog.add(
          Drama(
            id: edition.id,
            title: edition.title,
            tags: edition.tags,
            publishedIds: edition.publishedIds,
            episodes: clips,
          ),
        );
      }
      for (final drama in catalog) {
        await _checkAutoplay(tester, library, drama, playToEnd: fullRun);
      }
    }, timeout: Timeout.none);
  }
  if (const bool.fromEnvironment('SABLEEN_VERIFY_PUBLIC_RANGES')) {
    for (final category in Publisher.values) {
      testWidgets('Public ${category.name} MP4 ranges and offline restore', (
        tester,
      ) async {
        final disk = _TestPreferences();
        addTearDown(() => disk.clear(allowList: disk.keys));
        final library = Library(disk);
        await library.restore();
        final drama = library.dramas.firstWhere(
          (d) =>
              library.publishers[d.id] == category &&
              d.episodes.any((e) => e.isPreview),
        );
        final episode = drama.episodes.firstWhere((e) => e.isPreview);
        final directory = await Directory.systemTemp.createTemp(
          'sableen-ranges-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final watch = Stopwatch()..start();
        final url = await openProgressivePlayback(
          source: episode.url,
          size: episode.bytes!,
          proxyRoute: await systemMediaRoute(Uri.parse(episode.url)),
        );
        addTearDown(() => closeCencPlayback(url: url));
        await tester.pumpWidget(
          MaterialApp(
            home: Theater(
              library: library,
              drama: drama,
              initial: drama.episodes.indexOf(episode),
              openCenc: (_, _, _) async => PlaybackSource(url, preview: true),
            ),
          ),
        );
        final player = tester
            .widget<Video>(find.byType(Video))
            .controller
            .player;
        Future<void> until(String phase, bool Function() ready) async {
          final timer = Stopwatch()..start();
          while (!ready()) {
            if (timer.elapsed > const Duration(seconds: 30)) {
              fail('$phase timed out at ${player.state.position}');
            }
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        await until(
          'Playback',
          () =>
              (player.state.width ?? 0) > 0 &&
              player.state.position > Duration.zero &&
              !player.state.buffering,
        );
        final native = player.platform as NativePlayer;
        await _waitForVideoOutput(tester, native);
        final elapsed = watch.elapsedMilliseconds;
        expect(
          player.state.duration.inMilliseconds,
          closeTo(episode.durationMs!, 300),
        );
        debugPrint(
          '${category.name} public preview ${player.state.width}x${player.state.height} at ${elapsed}ms, hwdec=${await native.getProperty('hwdec-current')}, duration=${player.state.duration}',
        );
        await tester.sendPlaybackKey(LogicalKeyboardKey.space);
        await until(
          'Pause',
          () =>
              !player.state.playing &&
              find.byType(Slider).evaluate().isNotEmpty,
        );
        final mid = episode.durationMs! ~/ 2;
        tester.widget<Slider>(find.byType(Slider)).onChangeEnd!(mid.toDouble());
        await until(
          'Seek',
          () =>
              (player.state.position.inMilliseconds - mid).abs() < 550 &&
              library.latest(drama.id)?.positionMs == mid,
        );
        await tester.sendPlaybackKey(LogicalKeyboardKey.space);
        await until('EOF', () => player.state.completed);
        await _unmountPlayer(tester, player);
        expect(await _loopbackStatus(Uri.parse(url)), 404);
        await library.pendingWrites;
        final queue = DownloadQueue(directory: () async => directory);
        queue.add(drama.title, episode);
        final job = queue.jobs[episode.sha256]!;
        await until(
          'Download',
          () => !job.busy && job.state != DownloadState.queued,
        );
        expect(job.state, DownloadState.saved, reason: job.error);
        final restored = DownloadQueue(directory: () async => directory);
        await restored.restore([drama]);
        expect(restored.jobs[episode.sha256]?.state, DownloadState.saved);
        final path = await restored.localPath(episode);
        expect(await File(path!).length(), episode.bytes);
        await _playRestoredFile(tester, path, episode.durationMs!);
        debugPrint('${category.name} verified ${job.received} bytes');
      });
    }
  }
  const high = String.fromEnvironment('SABLEEN_PORTRAIT_720');
  const low = String.fromEnvironment('SABLEEN_PORTRAIT_360');
  const count = int.fromEnvironment('SABLEEN_CENC_EPISODES');
  const clip = String.fromEnvironment('SABLEEN_CENC_TEST_FILE');
  const series = String.fromEnvironment('SABLEEN_CENC_SERIES');
  if (high.isNotEmpty && low.isNotEmpty) {
    testWidgets('Portrait CENC keyboard, quality and resume', (tester) async {
      final files = {
        (720, 1280): [await _materializeFixture(high)],
        (360, 640): [await _materializeFixture(low)],
      };
      final run = _FixtureRun(tester, files, 2, 25000);
      await _enterMobileTheater();
      await run.start();
      final player = run.player;
      expect(player.state.width, 360);
      await tester.pump();
      final viewport = tester.getSize(find.byType(Video));
      expect(viewport.width / viewport.height, closeTo(9 / 16, .001));
      await run.waitFor('swipe warmup', () => run.sessions.containsValue('2'));
      await run.sample('warmup');
      await run.key(LogicalKeyboardKey.space);
      await run.waitFor('pause', () => !player.state.playing);
      final start = player.state.position.inMilliseconds;
      for (final delta in [5000, 0, 5000]) {
        await run.key(
          delta == 0
              ? LogicalKeyboardKey.arrowLeft
              : LogicalKeyboardKey.arrowRight,
        );
        await run.waitFor(
          'seek $delta',
          () =>
              (player.state.position.inMilliseconds - start - delta).abs() <
                  550 &&
              !player.state.buffering,
        );
      }
      final picture = tester.getCenter(find.byType(Video));
      final reach = Offset(viewport.width * .38, 0);
      for (final (where, delta) in [
        (picture - reach, 0),
        (picture + reach, 5000),
      ]) {
        await tester.tapAt(where);
        await run.waitFor(
          'tap seek $delta',
          () =>
              !player.state.playing &&
              !player.state.buffering &&
              (player.state.position.inMilliseconds - start - delta).abs() <
                  550,
        );
      }
      final paused = player.state.position;
      for (final edge in [720, 360]) {
        final old = run.url;
        await tester.tap(
          find.byKey(const ValueKey('playback-quality')).hitTestable(),
        );
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 5),
        );
        await tester.tap(find.byKey(ValueKey('quality-$edge')));
        await run.waitFor(
          'quality $edge',
          () =>
              player.state.width == edge &&
              player.state.height == edge * 16 ~/ 9 &&
              (player.state.position - paused).inMilliseconds.abs() < 800 &&
              !player.state.buffering,
        );
        expect(player.state.playing, isFalse);
        await _waitForVideoOutput(tester, player.platform as NativePlayer);
        expect(await _loopbackStatus(old), 404);
        await run.sample('quality-$edge');
      }
      await run.key(LogicalKeyboardKey.space);
      await run.waitFor(
        'resume',
        () => player.state.playing && player.state.position > paused,
      );
      for (final id in ['2', '1']) {
        final old = run.url;
        await run.key(
          id == '2' ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp,
        );
        await run.decoded(id);
        expect(await _loopbackStatus(old), 404);
      }
      await run.waitFor(
        'restored position',
        () => player.state.position >= paused - const Duration(seconds: 1),
      );
      await run.exit();
      await run.start();
      await run.waitFor(
        're-entry',
        () => run.player.state.position >= paused - const Duration(seconds: 1),
      );
      await run.exit();
    });
  }
  if (count > 1 && (series.isNotEmpty || clip.isNotEmpty)) {
    testWidgets('CENC automatic run of $count episodes', (tester) async {
      // Fetch the files before timing playback. Keep only paths in Dart while
      // the native player switches between independently encoded episodes.
      final files = series.isEmpty
          ? {
              (48, 32): [await _materializeFixture(clip)],
            }
          : {
              (720, 1280): [
                for (var i = 1; i <= count; i++)
                  await _materializeFixture('$series/$i.mp4'),
              ],
            };
      final run = _FixtureRun(
        tester,
        files,
        count,
        series.isEmpty ? 1000 : 2000,
      );
      await _enterMobileTheater();
      await run.start(observeSeries: true);
      final player = run.player;
      final decoders = <String, int>{};
      for (var i = 1; i <= count; i++) {
        final id = '$i';
        await run.waitFor(
          'decoded episode $id',
          () => run.observations.containsKey(id),
        );
        final observation = run.observations[id]!;
        expect(run.sessions[observation.uri], id);
        if (series.isNotEmpty) expect(observation.height, 1280);
        final decoder = observation.decoder;
        decoders.update(decoder, (n) => n + 1, ifAbsent: () => 1);
        if (i == 1 || i % 20 == 0 || i == count) {
          await run.sample('episode-$i');
        }
        expect(
          tester.widget<Video>(find.byType(Video)).controller.player,
          same(player),
        );
        if (i == count ~/ 2) tester.binding.handleMemoryPressure();
      }
      await run.waitFor('last completion', () => player.state.completed);
      expect(
        run.observations.keys,
        orderedEquals(run.drama.episodes.map((episode) => episode.id)),
      );
      await run.exit();
      expect(run.library.writeFailed, isFalse);
      final completed = run.library.history.where((entry) => entry.completed);
      expect(
        completed.map((e) => e.episode).toSet(),
        run.drama.episodes.map((e) => e.id).toSet(),
      );
      debugPrint(
        'CENC completed ${completed.length} episodes, decoders $decoders',
      );
    }, timeout: Timeout.none);
  }
}

// Only the production completion handler may advance the playlist.
Future<void> _checkAutoplay(
  WidgetTester tester,
  Library library,
  Drama drama, {
  required bool playToEnd,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Theater(library: library, drama: drama, initial: 0),
    ),
  );
  Player current() =>
      tester.widget<Video>(find.byType(Video)).controller.player;
  final player = current();
  final native = player.platform as NativePlayer;
  final transition = Stopwatch();
  final events = player.stream.completed.where((done) => done).listen((_) {
    transition
      ..reset()
      ..start();
  });
  final manifests = <Uri>{};
  try {
    for (final (index, episode) in drama.episodes.indexed) {
      final timer = Stopwatch()..start();
      final label = '${drama.id} episode ${index + 1}';
      final priorDuration = playToEnd && index > 0
          ? drama.episodes[index - 1].durationMs!
          : 0;
      final deadline = Duration(milliseconds: priorDuration + 60000);
      int? delay;
      while (true) {
        await tester.pump(const Duration(milliseconds: 80));
        final state = player.state;
        if (timer.elapsed > deadline) {
          fail('$label stalled at ${state.position} of ${state.duration}');
        }
        final address = state.playlist.medias.singleOrNull?.uri;
        if (address == null ||
            !state.playing ||
            state.buffering ||
            state.position <= Duration.zero ||
            (state.width ?? 0) <= 0 ||
            (state.duration.inMilliseconds - episode.durationMs!).abs() >
                1000) {
          continue;
        }
        // Check the output at the first advancing frame and again before
        // seeking. Intermediate playhead samples need no native round trip.
        final readyToSeek = state.position.inMilliseconds >= 3200;
        if (!readyToSeek && (index == 0 || delay != null)) continue;
        final uri = Uri.parse(address);
        if (manifests.contains(uri) ||
            await native.getProperty('vo-configured') != 'yes') {
          continue;
        }
        if (index > 0) {
          expect(transition.isRunning, isTrue);
          delay ??= transition.elapsedMilliseconds;
        }
        if (!readyToSeek) continue;
        expect(current(), same(player));
        expect(uri.host, '127.0.0.1');
        manifests.add(uri);
        if (index > 0) {
          transition.stop();
          expect(
            library.latest(drama.id, drama.episodes[index - 1].id)?.completed,
            isTrue,
          );
        }
        debugPrint(
          'AUTOPLAY $label ${state.width}x${state.height} '
          'hwdec=${await native.getProperty('hwdec-current')} '
          'manifest=${uri.pathSegments.last} advanceMs=$delay',
        );
        if (!playToEnd) {
          await player.seek(state.duration - const Duration(seconds: 4));
        }
        break;
      }
    }
    final finish = Stopwatch()..start();
    bool finished() =>
        library.latest(drama.id, drama.episodes.last.id)?.completed == true;
    final end = Duration(
      milliseconds: (playToEnd ? drama.episodes.last.durationMs! : 0) + 45000,
    );
    while (!finished() && finish.elapsed < end) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(finished(), isTrue);
  } finally {
    await events.cancel();
    await _unmountPlayer(tester, player);
  }
  await library.pendingWrites;
  expect(library.writeFailed, isFalse);
  for (final episode in drama.episodes) {
    final progress = library.latest(drama.id, episode.id);
    expect(progress?.completed, isTrue, reason: episode.id);
    if (playToEnd) {
      expect(
        progress!.watchedMs,
        greaterThanOrEqualTo(episode.durationMs! * .9),
        reason: 'Incomplete viewing time for ${episode.id}',
      );
    }
  }
  for (final uri in manifests) {
    await expectLater(
      Socket.connect(uri.host, uri.port),
      throwsA(isA<SocketException>()),
    );
  }
  debugPrint(
    'AUTOPLAY_DONE ${drama.id} completed=${drama.episodes.length} closed=${manifests.length}',
  );
}

// Reopen the verified local media in a fresh decoder. The Android HLS
// manifest contains byte ranges into the same downloaded transport stream.
Future<void> _playRestoredFile(
  WidgetTester tester,
  String path,
  int duration,
) async {
  final player = Player(
    configuration: PlayerConfiguration(
      bufferSize: playbackDemuxAheadBytes,
      protocolWhitelist: const ['file'],
    ),
  );
  try {
    final controller = VideoController(player);
    await tester.pumpWidget(
      MaterialApp(home: Video(controller: controller, controls: null)),
    );
    await openPlayerMedia(player, Media(path), play: true, active: () => true);
    final deadline = Stopwatch()..start();
    while ((player.state.width ?? 0) == 0 ||
        player.state.position.inMilliseconds < 500 ||
        player.state.buffering) {
      if (deadline.elapsed > const Duration(seconds: 12)) {
        fail('Offline playback stalled at ${player.state.position}');
      }
      await tester.pump(const Duration(milliseconds: 80));
    }
    await _waitForVideoOutput(tester, player.platform as NativePlayer);
    expect(player.state.duration.inMilliseconds, closeTo(duration, 1000));
    debugPrint(
      'Offline ${player.state.width}x${player.state.height} at ${player.state.position} of ${player.state.duration}',
    );
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await player.dispose();
  }
}

// On Android the surface can be resized between the first position event
// and the decoder finishing its video output configuration.
Future<void> _waitForVideoOutput(
  WidgetTester tester,
  NativePlayer native,
) async {
  final timer = Stopwatch()..start();
  while (await native.getProperty('vo-configured') != 'yes') {
    if (timer.elapsed > const Duration(seconds: 8)) {
      fail('Video output did not become ready');
    }
    await tester.pump(const Duration(milliseconds: 40));
  }
}

class _FixtureRun {
  _FixtureRun(this.tester, this.files, int count, int duration) {
    addTearDown(() => disk.clear(allowList: disk.keys));
    drama = Drama(
      id: 'cenc-run',
      title: 'CENC',
      tags: const [],
      episodes: [
        for (var i = 1; i <= count; i++)
          Episode(
            id: '$i',
            title: '第$i集',
            url: 'https://example.org/$i.mp4',
            durationMs: duration,
            listedMs: duration,
          ),
      ],
    );
  }

  final WidgetTester tester;
  final Map<(int, int), List<String>> files;
  late final initialSize = selectRendition(
    files.keys,
    defaultPlaybackShortEdge,
    (size) => min(size.$1, size.$2),
  )!;
  final disk = _TestPreferences();
  final sessions = <Uri, String>{};
  final observations = <String, ({Uri uri, int? height, String decoder})>{};
  StreamSubscription<Duration>? _positionEvents;
  late final library = Library(disk);
  late final Drama drama;
  late Player player;
  Uri get url => Uri.parse(player.state.playlist.medias.single.uri);

  Future<void> start({bool observeSeries = false}) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await sample('before');
    final watch = Stopwatch()..start();
    final observerReady = observeSeries ? Completer<void>() : null;
    await tester.pumpWidget(
      MaterialApp(
        theme: theaterTheme(Brightness.dark, null, Palette.monet),
        home: Theater(
          library: library,
          drama: drama,
          initial: 0,
          openCenc: (episode, _, request) async {
            await observerReady?.future;
            final selected = selectRendition(
              files.entries,
              request.shortEdge,
              (entry) => min(entry.key.$1, entry.key.$2),
              exact: request.exact,
            );
            if (selected == null) {
              throw const PlaybackSourceUnavailable();
            }
            final tracks = selected.value;
            final path = tracks.length == 1
                ? tracks.single
                : tracks[int.parse(episode.id) - 1];
            final url = await openCencPlayback(
              source: path,
              size: await File(path).length(),
              proxyRoute: 'DIRECT',
              keysJson: '{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}',
            );
            sessions[Uri.parse(url)] = episode.id;
            return PlaybackSource(
              url,
              selected: min(selected.key.$1, selected.key.$2),
              qualities: [
                if (files.length > 1)
                  for (final (w, h) in files.keys)
                    HongguoQuality(width: w, height: h),
              ],
            );
          },
        ),
      ),
    );
    player = tester.widget<Video>(find.byType(Video)).controller.player;
    final native = player.platform as NativePlayer;
    if (observeSeries) {
      // A one-second clip can advance between two frames pumped by the test.
      final events = player.stream.position.listen(_observeEpisode);
      _positionEvents = events;
      addTearDown(events.cancel);
      observerReady!.complete();
      await waitFor(
        'first decoded episode',
        () => observations.containsKey('1'),
      );
    } else {
      await decoded('1');
      await _waitForVideoOutput(tester, native);
    }
    final elapsed = watch.elapsedMilliseconds;
    final first = observations['1'];
    final height = first?.height ?? player.state.height;
    final decoder = first?.decoder ?? await native.getProperty('hwdec-current');
    debugPrint(
      'CENC ${initialSize.$1}x$height advancing at ${elapsed}ms, hwdec=$decoder',
    );
  }

  Future<void> _observeEpisode(Duration position) async {
    final state = player.state;
    final address = state.playlist.medias.singleOrNull?.uri;
    if (address == null ||
        position <= Duration.zero ||
        (state.width, state.height) != initialSize ||
        !state.playing ||
        state.buffering) {
      return;
    }
    final uri = Uri.parse(address);
    final id = sessions[uri];
    if (id == null || observations.containsKey(id)) return;

    final native = player.platform as NativePlayer;
    // The advancing clock implies initialization. Read the native properties
    // before yielding so they describe the media that emitted this position.
    final [path, output, decoder] = await Future.wait([
      for (final property in ['path', 'vo-configured', 'hwdec-current'])
        native.getProperty(property, waitForInitialization: false),
    ]);
    if (path == address && output == 'yes') {
      observations.putIfAbsent(
        id,
        () => (uri: uri, height: state.height, decoder: decoder),
      );
    }
  }

  Future<void> key(LogicalKeyboardKey key) async {
    await tester.sendPlaybackKey(key);
    await tester.pump(const Duration(milliseconds: 80));
  }

  Future<void> decoded(String id) => waitFor(
    'episode $id',
    () =>
        player.state.playlist.medias.length == 1 &&
        sessions[url] == id &&
        (player.state.width, player.state.height) == initialSize &&
        player.state.position > Duration.zero &&
        player.state.playing &&
        !player.state.buffering,
  );

  Future<void> waitFor(String label, bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready()) {
      if (watch.elapsed > const Duration(seconds: 12)) {
        fail(
          '$label timed out, ${player.state.position}, ${player.state.width}x${player.state.height}, playing=${player.state.playing}, sessions=${sessions.length}',
        );
      }
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  Future<void> sample(String phase) async {
    debugPrint('SABLEEN_SAMPLE $phase rss=${ProcessInfo.currentRss}');
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> exit() async {
    await _positionEvents?.cancel();
    await _unmountPlayer(tester, player);
    await tester.pump(const Duration(seconds: 1));
    await library.pendingWrites;
    for (final uri in sessions.keys) {
      expect(await _loopbackStatus(uri), 404);
    }
    debugPrint('Closed ${sessions.length} CENC sessions');
    sessions.clear();
    await sample('exit');
  }
}
