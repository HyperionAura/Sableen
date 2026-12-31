import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/design.dart';
import 'package:sableen/episode_swipe.dart';
import 'package:sableen/playback_chrome.dart';
import 'package:sableen/playback_feedback.dart';
import 'package:sableen/playback_shortcuts.dart';
import 'package:sableen/playback_window.dart';
import 'package:sableen/player_sheet.dart';

void main() {
  test(
    'Portrait dramas fit a 9:16 stage without stretching wide originals',
    () {
      expect(playbackStageWidth(const Size(1920, 1080), 9 / 16), 607.5);
      expect(playbackStageWidth(const Size(900, 1280), 9 / 16), 720);
      expect(playbackStageWidth(const Size(360, 800), 9 / 16), 360);
      expect(playbackStageWidth(const Size(1200, 800), 3 / 4), 600);
      expect(playbackStageWidth(const Size(1200, 800), 16 / 9), 1200);
    },
  );

  for (final screen in const [
    Size(360, 820),
    Size(900, 1280),
    Size(1600, 900),
  ]) {
    testWidgets('Tap edges, pause and vertical swipes coexist on $screen', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(screen);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final seeks = <int>[];
      final steps = <int>[];
      var toggles = 0;
      final width = playbackStageWidth(screen, 9 / 16);
      const frame = ValueKey('portrait-frame');
      await tester.pumpWidget(
        MaterialApp(
          home: EpisodeSwipe(
            enabled: true,
            preview: (_) => (series: 'a', episode: '2', label: 'Next'),
            onStep: (offset) {
              steps.add(offset);
              return true;
            },
            picture: Center(
              child: SizedBox(
                width: width,
                child: const AspectRatio(key: frame, aspectRatio: 9 / 16),
              ),
            ),
            overlay: PlaybackTapZones(
              pictureWidth: width,
              onSeek: seeks.add,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => toggles++,
              ),
            ),
          ),
        ),
      );
      final center = tester.getCenter(find.byKey(frame));
      final edge = Offset(width * .38, 0);
      await tester.tapAt(center - edge);
      await tester.tapAt(center);
      await tester.tapAt(center + edge);
      await tester.dragFrom(center + edge, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(seeks, [-5000, 5000]);
      expect(toggles, 1);
      expect(steps, [1]);
    });
  }

  testWidgets(
    'terminal failures offer actions without a countdown at large text sizes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 260));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var calls = 0;
      Future<void> show(PlaybackIssue issue) => tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: PlaybackFailure(
                issue: issue,
                retry: () => calls++,
                details: Uri.https('hongguoduanju.com', '/detail', {
                  'series_id': '12345',
                }),
              ),
            ),
          ),
        ),
      );
      await show(PlaybackIssue.limited);
      expect(find.text('红果已限制请求频率，请稍后再试'), findsOneWidget);
      expect(find.textContaining('秒后自动重试'), findsNothing);
      expect(find.text('播放失败，重试'), findsOneWidget);
      expect(find.text('在红果官网查看本剧'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await show(PlaybackIssue.empty);
      expect(find.text('红果未返回本集的播放地址'), findsOneWidget);
      expect(find.textContaining('秒后自动重试'), findsNothing);
      final retry = find.text('播放失败，重试');
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      expect(calls, 1);
      await show(PlaybackIssue.missingVideo);
      expect(find.text('无法解码本集画面'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'fast loads never flash, sustained waits stay readable and dismiss',
    (tester) async {
      Future<void> show(String? label, {bool reduced = false}) =>
          tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(disableAnimations: reduced),
                child: Scaffold(body: PlaybackWait(label: label)),
              ),
            ),
          );

      await show('正在打开视频');
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await show(null);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await show('正在打开视频');
      await tester.pump(const Duration(milliseconds: 150));
      await show('正在缓冲');
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.bySemanticsLabel('正在缓冲'), findsOneWidget);
      await show('正在缓冲', reduced: true);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.hourglass_top_rounded), findsOneWidget);
      await show(null);
      expect(find.text('正在缓冲'), findsNothing);
    },
  );

  testWidgets('switching titles during a fade releases the previous poster', (
    tester,
  ) async {
    const first = AssetImage('assets/brand/sableen.png');
    const second = ResizeImage(first, width: 96);
    Future<void> show(ImageProvider? poster, {bool reduced = false}) =>
        tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(disableAnimations: reduced),
              child: PlaybackWait(
                label: poster == null ? null : '正在打开视频',
                poster: poster,
                showPosterImmediately: true,
              ),
            ),
          ),
        );
    await show(first);
    expect(find.image(first), findsOneWidget);
    await show(null);
    await tester.pump(const Duration(milliseconds: 50));
    await show(second);
    await tester.pump(const Duration(milliseconds: 170));
    expect(find.image(first), findsNothing);
    expect(find.image(second), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await show(null);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    await show(first, reduced: true);
    await show(null, reduced: true);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('a held swipe cannot switch to a different destination', (
    tester,
  ) async {
    var target = (series: 'a', episode: '2', label: '第2集');
    final steps = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: EpisodeSwipe(
          picture: const ColoredBox(color: Colors.black),
          enabled: true,
          preview: (_) => target,
          onStep: (step) {
            steps.add(step);
            return true;
          },
        ),
      ),
    );
    final start = tester.getCenter(find.byType(EpisodeSwipe));
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, -140));
    await tester.pump();
    expect(find.text(target.label), findsOneWidget);
    target = (series: 'b', episode: '2', label: '第2集');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(steps, isEmpty);
    await tester.drag(find.byType(EpisodeSwipe), const Offset(0, -160));
    await tester.pumpAndSettle();
    expect(steps, [1]);
  });

  test('Local landscape rotation also rotates system insets', () {
    final rotated = clockwisePlaybackViewport(
      const MediaQueryData(
        size: Size(400, 800),
        padding: EdgeInsets.fromLTRB(0, 38, 4, 16),
        viewInsets: EdgeInsets.only(bottom: 300),
        displayFeatures: [
          ui.DisplayFeature(
            bounds: Rect.fromLTWH(0, 394, 400, 12),
            type: ui.DisplayFeatureType.hinge,
            state: ui.DisplayFeatureState.postureHalfOpened,
          ),
        ],
      ),
    );
    expect(rotated.size, const Size(800, 400));
    expect(rotated.padding, const EdgeInsets.fromLTRB(38, 4, 16, 0));
    expect(rotated.viewInsets, const EdgeInsets.only(right: 300));
    expect(
      rotated.displayFeatures.single.bounds,
      const Rect.fromLTWH(394, 0, 12, 400),
    );
  });

  test('A half-open zero-width fold still divides the viewport', () {
    const folded = MediaQueryData(
      size: Size(840, 660),
      displayFeatures: [
        ui.DisplayFeature(
          bounds: Rect.fromLTWH(0, 400, 840, 0),
          type: ui.DisplayFeatureType.fold,
          state: ui.DisplayFeatureState.postureHalfOpened,
        ),
      ],
    );
    expect(playbackPane(folded), const Rect.fromLTWH(0, 0, 840, 400));
  });

  testWidgets('The playback viewport and picker stay in the same fold pane', (
    tester,
  ) async {
    const size = Size(920, 800);
    const pane = Rect.fromLTRB(324, 0, 920, 800);
    const hinge = ui.DisplayFeature(
      bounds: Rect.fromLTWH(300, 0, 24, 800),
      type: ui.DisplayFeatureType.hinge,
      state: ui.DisplayFeatureState.postureHalfOpened,
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: theaterTheme(Brightness.dark, null, Palette.monet),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.only(left: 32, right: 26, bottom: 20),
            systemGestureInsets: const EdgeInsets.only(left: 20, right: 22),
            displayFeatures: const [hinge],
          ),
          child: child!,
        ),
        home: Builder(
          builder: (context) => PlaybackViewport(
            pane: playbackPane(MediaQuery.of(context)),
            rotated: false,
            child: Builder(
              builder: (context) {
                final local = MediaQuery.of(context);
                expect(local.size, pane.size);
                expect(
                  local.padding,
                  const EdgeInsets.only(right: 26, bottom: 20),
                );
                expect(
                  local.systemGestureInsets,
                  const EdgeInsets.only(right: 22),
                );
                return Material(
                  child: PlaybackChrome(
                    visible: true,
                    portrait: true,
                    back: const BackButton(),
                    actions: const [],
                    title: '折叠屏测试',
                    episode: '第1集',
                    settings: const [],
                    transport: Slider(value: .5, onChanged: (_) {}),
                    onPickEpisode: () => showPlayerSheet<void>(
                      context: context,
                      rotated: false,
                      sidePanel: true,
                      builder: (_) =>
                          const SizedBox(height: 100, child: Text('分集列表')),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    final picker = find.byTooltip('选集');
    expect(tester.getRect(picker).left, greaterThan(pane.left));
    expect(tester.getRect(picker).right, lessThanOrEqualTo(pane.right - 26));
    await tester.tap(picker);
    await tester.pumpAndSettle();
    final sheet = tester.getRect(find.byType(BottomSheet));
    expect(sheet.left, greaterThanOrEqualTo(pane.left));
    expect(sheet.right, lessThanOrEqualTo(pane.right));
    expect(find.text('分集列表').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Episode swipes retain the video subtree and dispatch once', (
    tester,
  ) async {
    final steps = <int>[];
    const key = ValueKey('picture');
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(),
          child: EpisodeSwipe(
            picture: const ColoredBox(key: key, color: Colors.black),
            enabled: true,
            preview: (step) =>
                step == 1 ? (series: 'a', episode: '2', label: '第2集') : null,
            onStep: (step) {
              if (step < 0) return false;
              steps.add(step);
              return true;
            },
          ),
        ),
      ),
    );

    final picture = find.byKey(key);
    final initialElement = tester.element(picture);
    final start = tester.getCenter(picture);
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, -26));
    await gesture.moveBy(const Offset(0, -130));
    await tester.pump();
    expect(tester.getCenter(picture).dy, lessThan(start.dy));
    expect(find.text('第2集'), findsOneWidget);
    expect(tester.element(picture), same(initialElement));
    await gesture.up();
    await tester.pump();
    expect(find.text('第2集'), findsNothing);
    await tester.pumpAndSettle();
    expect(steps, [1]);
    expect(tester.getCenter(picture), start);
    expect(tester.element(picture), same(initialElement));

    await tester.drag(picture, const Offset(0, 150));
    await tester.pumpAndSettle();
    expect(steps, [1]);
    expect(tester.getCenter(picture), start);
  });

  testWidgets(
    'A mouse swipe can reverse an episode change during spring back',
    (tester) async {
      var episode = 2;
      final steps = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: EpisodeSwipe(
            enabled: true,
            picture: const ColoredBox(color: Colors.black),
            overlay: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => fail('The swipe toggled playback'),
              onDoubleTap: () => fail('The swipe toggled fullscreen'),
            ),
            preview: (step) => (
              series: 'a',
              episode: '${episode + step}',
              label: '第${episode + step}集',
            ),
            onStep: (step) {
              episode += step;
              steps.add(episode);
              return true;
            },
          ),
        ),
      );
      final center = tester.getCenter(find.byType(EpisodeSwipe));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: center);
      for (final delta in [27.0, -27.0]) {
        await mouse.down(center - Offset(0, delta * 4));
        for (var i = 0; i < 8; i++) {
          await mouse.moveBy(Offset(0, delta));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await mouse.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 65));
      }
      await mouse.removePointer();
      await tester.pumpAndSettle();
      expect(steps, [1, 2]);
    },
  );

  testWidgets('Reduced motion keeps the picture stationary during a swipe', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    var steps = 0;
    const key = ValueKey('picture');
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(),
          child: EpisodeSwipe(
            picture: const ColoredBox(key: key, color: Colors.black),
            enabled: true,
            preview: (_) => (series: 'a', episode: '2', label: '第2集'),
            onStep: (_) {
              steps++;
              return true;
            },
          ),
        ),
      ),
    );
    final start = tester.getCenter(find.byKey(key));
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, -28));
    await gesture.moveBy(const Offset(0, -130));
    await tester.pump();
    expect(tester.getCenter(find.byKey(key)), start);
    await gesture.up();
    expect(steps, 1);
  });

  for (final size in const [
    Size(320, 640),
    Size(360, 840),
    Size(540, 700),
    Size(720, 360),
    Size(1180, 820),
    Size(1960, 840),
  ]) {
    testWidgets('Playback controls fit $size with scaled text', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      var activations = 0;
      final pictureWidth = playbackStageWidth(size, 9 / 16);
      await tester.pumpWidget(
        MaterialApp(
          theme: theaterTheme(Brightness.dark, null, Palette.monet),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: PlaybackChrome(
              visible: true,
              portrait: size.height > size.width,
              pictureWidth: pictureWidth,
              quickSetting: TextButton.icon(
                onPressed: () {},
                icon: const Icon(Icons.tune_rounded),
                label: const Text('1080P'),
              ),
              back: const BackButton(),
              onNextRecommendation: () => activations += 2,
              actions: [
                for (var i = 0; i < 7; i++)
                  IconButton.filledTonal(
                    onPressed: () {},
                    icon: const Icon(Icons.more_horiz),
                  ),
              ],
              title: '十八岁太奶奶驾到重整家族荣耀第五季',
              episode: '第466集',
              onPickEpisode: () => activations++,
              settings: [
                TextButton(onPressed: () {}, child: const Text('1080×1920')),
              ],
              transport: Slider(value: .5, onChanged: (_) {}),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        tester
            .getRect(find.text('1080P'))
            .overlaps(tester.getRect(find.byType(BackButton))),
        isFalse,
      );
      final switchTitle = find.widgetWithText(TextButton, '换一部');
      expect(
        tester
            .getRect(switchTitle)
            .overlaps(tester.getRect(find.text('1080P'))),
        isFalse,
      );
      await tester.tap(switchTitle);
      await tester.tap(find.byTooltip('选集'));
      expect(activations, 3);
      expect(find.byType(Slider).hitTestable(), findsOneWidget);
      final transport = tester.getRect(find.byType(Slider));
      expect(transport.center.dx, closeTo(size.width / 2, .01));
      if (size.width > 1000) {
        expect(transport.width, lessThanOrEqualTo(pictureWidth + 144));
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'Portrait controls stay near the bottom and keep landscape by the picture',
    (tester) async {
      tester.view.devicePixelRatio = 3.5;
      tester.view.physicalSize = const Size(1272, 2772);
      final viewport = tester.view.physicalSize / tester.view.devicePixelRatio;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlaybackChrome(
              visible: true,
              portrait: true,
              videoAspectRatio: 16 / 9,
              back: const BackButton(),
              onWatchLandscape: () {},
              onPickEpisode: () {},
              title: '横屏剧集',
              episode: '第1集',
              settings: const [],
              transport: Slider(value: .25, onChanged: (_) {}),
              actions: [
                IconButton(
                  onPressed: () {},
                  tooltip: '收藏',
                  icon: const Icon(Icons.bookmark_outline),
                ),
                IconButton(
                  onPressed: () {},
                  tooltip: '下载',
                  icon: const Icon(Icons.download_outlined),
                ),
                IconButton(
                  onPressed: () {},
                  tooltip: '更多',
                  icon: const Icon(Icons.more_horiz_rounded),
                ),
              ],
            ),
          ),
        ),
      );
      final picture = portraitWideVideoAlignment.inscribe(
        Size(viewport.width, viewport.width * 9 / 16),
        Offset.zero & viewport,
      );
      final landscape = tester.getRect(
        find.widgetWithText(FilledButton, '横屏观看'),
      );
      final picker = tester.getRect(find.byTooltip('选集'));
      final favorite = tester.getRect(find.byTooltip('收藏'));
      final download = tester.getRect(find.byTooltip('下载'));
      final more = tester.getRect(find.byTooltip('更多'));
      expect(landscape.top, closeTo(picture.bottom + 8, 1));
      expect(picker.top, greaterThan(650));
      expect(favorite.right, greaterThan(320));
      expect(
        tester.getSize(
          find.widgetWithIcon(IconButton, Icons.download_outlined),
        ),
        const Size.square(48),
      );
      expect(download.top - favorite.bottom, greaterThanOrEqualTo(12));
      expect(more.top - download.bottom, greaterThanOrEqualTo(12));
      expect(more.bottom, lessThan(picker.top));
      final chevron = tester.getRect(find.byIcon(Icons.chevron_right_rounded));
      expect(picker.right - chevron.right, closeTo(16, 1));
      expect(
        tester.getRect(find.byType(Slider)).bottom,
        closeTo(viewport.height - 12, 1),
      );
      expect(tester.getTopLeft(find.byType(BackButton)).dy, lessThan(24));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'The playback menu opens above the bottom controls at large text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 420);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      String? selected;
      await tester.pumpWidget(
        MaterialApp(
          theme: theaterTheme(Brightness.dark, null, Palette.monet),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: PlaybackChrome(
              visible: true,
              portrait: true,
              back: const BackButton(),
              onPickEpisode: () {},
              title: '十八岁太奶奶驾到，重整家族荣耀第五季',
              episode: '第466集',
              settings: const [],
              transport: Slider(value: .5, onChanged: (_) {}),
              actions: [
                PlaybackMenu<String>(
                  onOpened: () {},
                  onSelected: (value) => selected = value,
                  items: (_) => const [
                    PlaybackMenuAction(
                      value: 'fit',
                      label: '显示完整画面',
                      icon: Icons.aspect_ratio_rounded,
                    ),
                    PlaybackMenuAction(
                      value: 'pip',
                      label: '小窗播放',
                      icon: Icons.picture_in_picture_alt,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('更多播放设置'));
      await tester.pumpAndSettle();
      final pip = find.text('小窗播放');
      expect(pip.hitTestable(), findsOneWidget);
      expect(
        tester.getSize(find.byType(PopupMenuItem<String>).first).width,
        greaterThan(100),
      );
      await tester.tap(pip);
      await tester.pumpAndSettle();
      expect(selected, 'pip');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Player dialogs follow local landscape rotation', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    String? choice;
    await tester.pumpWidget(
      MaterialApp(
        theme: theaterTheme(Brightness.dark, null, Palette.monet),
        home: Scaffold(
          body: Center(
            child: RotatedBox(
              quarterTurns: 1,
              child: PlaybackMenu<String>(
                rotated: true,
                onOpened: () {},
                onSelected: (value) => choice = value,
                items: (context) {
                  expect(
                    MediaQuery.orientationOf(context),
                    Orientation.landscape,
                  );
                  return const [
                    PlaybackMenuAction(
                      value: 'fit',
                      label: '铺满画面',
                      icon: Icons.aspect_ratio_rounded,
                    ),
                  ];
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('更多播放设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('铺满画面'));
    await tester.pumpAndSettle();
    expect(choice, 'fit');
    expect(tester.takeException(), isNull);
  });
}
