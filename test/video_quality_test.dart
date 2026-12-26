import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sableen/hongguo_session.dart';
import 'package:sableen/playback_source.dart';
import 'package:sableen/src/rust/api/hongguo.dart';
import 'package:sableen/src/rust/api/library.dart';
import 'package:sableen/video_quality.dart';

class _PlayingVideo extends Fake implements Player {
  @override
  PlayerState get state => const PlayerState(width: 1920, height: 1080);
}

void main() {
  test(
    'fixture sizes and exact quality requests share the fallback policy',
    () {
      int edge((int, int) size) => size.$1 < size.$2 ? size.$1 : size.$2;
      const clip = (48, 32);
      const high = (720, 1280), low = (360, 640);
      const target = defaultPlaybackShortEdge;
      expect(selectRendition([clip], target, edge), clip);
      expect(selectRendition([high], target, edge), high);
      expect(selectRendition([high, low], target, edge), low);
      expect(selectRendition([low, high], target, edge, exact: true), isNull);
      expect(selectRendition([high, low], 720, edge, exact: true), high);
      expect(selectRendition([(0, 0)], target, edge), isNull);
    },
  );

  const file = VideoEncoding(
    width: 640,
    height: 360,
    url: 'https://cdn.example/preview.mp4',
    bytes: 1024,
    sha256: 'preview',
  );
  const episode = Episode(
    id: '12345',
    title: '第1集',
    url: 'https://cdn.example/preview.mp4',
    encodings: [file],
  );
  const tracks = [
    VideoTrack('1', null, null, w: 720, h: 1280),
    VideoTrack('2', null, null, w: 720, h: 1280),
    VideoTrack('3', null, null, w: 3840, h: 2160, albumart: true),
    VideoTrack('4', null, null, w: 1920, h: 1080, image: true),
  ];
  test('default requests and catalog variants use the 540p short edge', () {
    VideoEncoding encoding(int w, int h) => VideoEncoding(
      width: w,
      height: h,
      url: 'https://cdn.example/$w.mp4',
      bytes: 1024,
      sha256: '$w',
    );
    final high = encoding(1920, 1080);
    final portrait = encoding(720, 1280);
    final medium = encoding(540, 960);
    final low = encoding(854, 480);
    Episode cut(List<VideoEncoding> files) => Episode(
      id: '23456',
      title: '第二集',
      url: high.url,
      sha256: high.sha256,
      durationMs: 60000,
      listedMs: 60000,
      encodings: files,
    );
    final edge = PlaybackRequest(() => true).shortEdge;
    expect(edge, 540);
    final full = cut([low, high, medium, portrait]);
    expect(preferredEncoding(full, edge).url, medium.url);
    expect(preferredEncoding(full, 720).url, portrait.url);
    expect(preferredEncoding(full, 1080), same(full));
    expect(preferredEncoding(cut([high, low, portrait]), edge).url, low.url);
    expect(preferredEncoding(cut([high, portrait]), edge).url, portrait.url);
    expect(preferredEncoding(episode, edge), same(episode));
  });

  test('File and track choices exclude cover art and duplicate tracks', () {
    final choices = videoQualities(
      episode: episode,
      source: null,
      width: 720,
      height: 1280,
      tracks: tracks,
    );
    expect(choices.map((c) => c.shortEdge), [720, 360]);
    expect(choices.singleWhere((c) => c.selected).track?.id, '1');
    expect(choices.last.file, file);
  });

  test(
    'Unknown app dimensions never expose preview files as full episodes',
    () {
      const preview = Episode(
        id: '12345',
        title: '第1集',
        url: 'https://cdn.example/preview.mp4',
        page: 'https://hongguoduanju.com/player/1',
        bytes: 1024,
        sha256: 'preview',
        durationMs: 3000,
        listedMs: 60000,
        encodings: [file],
      );
      expect(
        videoQualities(
          episode: preview,
          source: const PlaybackSource('http://127.0.0.1/'),
          width: 720,
          height: 1280,
          tracks: tracks,
        ),
        isEmpty,
      );
    },
  );

  test('denials and explicit backoff stop automatic source reopening', () {
    for (final error in [
      const PlaybackRequestDenied(),
      'publisher range HTTP 401',
      'publisher range HTTP 403',
      'publisher range HTTP 429',
      'publisher range backoff',
      'Hongguo playback HTTP 401',
      'Hongguo playback HTTP 403',
    ]) {
      expect(isPlaybackRequestDenied(error), isTrue);
      expect(hongguoBackoff(error), isNull);
      expect(isHongguoIdentityLimited(error), isFalse);
    }
    expect(isPlaybackRequestDenied('publisher range HTTP 503'), isFalse);
  });

  test('recovery can step down only to another advertised rendition', () {
    const sizes = [
      HongguoQuality(width: 640, height: 360),
      HongguoQuality(width: 1080, height: 1920),
      HongguoQuality(width: 720, height: 1280),
      HongguoQuality(width: 0, height: 480),
    ];
    PlaybackSource selected(int edge) => PlaybackSource(
      'https://example.org/v',
      selected: edge,
      qualities: sizes,
    );
    expect(selected(1080).lowerShortEdge, 720);
    expect(selected(720).lowerShortEdge, 360);
    expect(selected(360).lowerShortEdge, isNull);
    expect(selected(0).lowerShortEdge, isNull);
  });

  testWidgets(
    'Portrait app streams replace preview choices at large text sizes',
    (tester) async {
      const source = PlaybackSource(
        'http://127.0.0.1/',
        selected: 720,
        qualities: [
          HongguoQuality(width: 1080, height: 1920),
          HongguoQuality(width: 720, height: 1280),
        ],
      );
      final choices = videoQualities(
        episode: episode,
        source: source,
        width: 720,
        height: 1280,
        tracks: tracks,
      );
      expect(choices.map((c) => c.shortEdge), [1080, 720]);
      expect(choices.singleWhere((c) => c.selected).size, '720×1280');
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(2)),
              child: QualityPicker(choices: choices, current: '720×1280'),
            ),
          ),
        ),
      );
      expect(find.text('1080P').hitTestable(), findsOneWidget);
      expect(find.text('360P'), findsNothing);
      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('All five quality rows fit above phone navigation insets', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 3.5;
    tester.view.physicalSize = const Size(1272, 2772);
    tester.view.padding = const FakeViewPadding(top: 140, bottom: 112);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    const source = PlaybackSource(
      'http://127.0.0.1/',
      selected: 1080,
      qualities: [
        HongguoQuality(width: 1920, height: 1080),
        HongguoQuality(width: 1280, height: 720),
        HongguoQuality(width: 960, height: 540),
        HongguoQuality(width: 854, height: 480),
        HongguoQuality(width: 640, height: 360),
      ],
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox())),
    );
    final selection = showVideoQuality(
      context: tester.element(find.byType(Scaffold)),
      player: _PlayingVideo(),
      episode: episode,
      source: source,
      rotated: false,
    );
    await tester.pumpAndSettle();
    for (final choice in source.qualities) {
      final row = find.byKey(ValueKey('quality-${choice.height}'));
      expect(row.hitTestable(), findsOneWidget);
      expect(
        tester.getBottomLeft(row).dy,
        lessThanOrEqualTo((2772 - 112) / 3.5),
      );
    }
    await tester.tap(find.text('360P'));
    await tester.pumpAndSettle();
    expect((await selection)?.size, '640×360');
  });

  testWidgets(
    'A single source lists its actual dimensions without synthetic tiers',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: QualityPicker(
              choices: [QualityChoice(854, 480, selected: true)],
              current: '854×480',
            ),
          ),
        ),
      );
      expect(find.textContaining('854×480'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
    },
  );
}
