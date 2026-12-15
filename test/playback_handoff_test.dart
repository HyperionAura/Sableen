import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sableen/handoff_sheet.dart';
import 'package:sableen/library.dart';
import 'package:sableen/playback_handoff.dart';
import 'package:sableen/src/rust/api/library.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Disk extends Fake implements SharedPreferencesAsync {}

void main() {
  testWidgets('Share switches to a keyboard-safe receiver on a narrow screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);
    final checkpoint = PlaybackHandoff.create('1234', '5678', 42000, 90000)!;
    PlaybackHandoff? received;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(1.6)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              child: const Text('打开接力'),
              onPressed: () async {
                received = await showHandoffShare(
                  context,
                  handoff: checkpoint,
                  title: '一部片名较长的作品',
                  episode: '第2集',
                  rotated: false,
                  canReceive: true,
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开接力'));
    await tester.pumpAndSettle();
    expect(find.text('第2集 · 0:42'), findsOneWidget);
    await tester.tap(find.text('接收'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用链接'));
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    await tester.enterText(field, 'https://example.com/');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(find.text('这个链接无法用于续看。'), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(380));
    await tester.enterText(field, checkpoint.uri.toString());
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(received?.uri, checkpoint.uri);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  test(
    'App and Web handoffs preserve the exact edition, episode and position',
    () {
      final original = PlaybackHandoff.create(
        'fr-15266',
        'fr-15266-3',
        65041,
        124231,
      )!;
      final web = original.webLink(
        Uri.parse('https://watch.example/app/?old=1#library'),
      );
      for (final link in [original.uri, web]) {
        final decoded = PlaybackHandoff.parse(link.toString());
        expect(decoded?.drama, 'fr-15266');
        expect(decoded?.episode, 'fr-15266-3');
        expect(decoded?.positionMs, 65041);
        expect(decoded?.durationMs, 124231);
      }
      expect(web.path, '/app/');
      expect(web.queryParameters.keys, [handoffQueryKey]);
    },
  );

  test('Malformed links and injected playback sources are rejected', () {
    const link = 'sableen://handoff/v1?d=1234&e=5678&p=65000&t=120000';
    for (final invalid in [
      '$link&d=7777',
      '$link&url=https://invalid.example/media',
      '$link#route',
      link.replaceFirst('handoff', 'other@handoff'),
      link.replaceFirst('handoff', 'handoff:9999'),
      link.replaceFirst('p=65000', 'p=-1'),
      link.replaceFirst('p=65000', 'p=120000'),
      link.replaceFirst('p=65000', 'p=65000%0A'),
      link.replaceFirst('t=120000', 't=86400001'),
      link.replaceFirst('e=5678', 'e=%2F5678'),
      'https://watch.example/?$handoffQueryKey=!!',
    ]) {
      expect(PlaybackHandoff.parse(invalid), isNull, reason: invalid);
    }
  });

  test(
    'Receiving a handoff resolves only the requested edition and cut',
    () async {
      const premiere = Episode(
        id: '12345',
        title: '第1集',
        url: 'https://media.example/1',
        durationMs: 10000,
        listedMs: 10000,
      );
      const finale = Episode(
        id: '67890',
        title: '第2集',
        url: 'https://media.example/2',
        durationMs: 30000,
        listedMs: 30000,
      );
      const series = Drama(
        id: '1234',
        title: '剧集',
        tags: [],
        episodes: [premiere, finale],
      );
      final library = Library(_Disk())..byId = {series.id: series};
      final match = await library.resolveHandoff(
        PlaybackHandoff.create(series.id, finale.id, 15500, 30000)!,
      );
      expect(match, (season: series, index: 1));
      expect(
        await library.resolveHandoff(
          PlaybackHandoff.create(series.id, '99999', 15500, 30000)!,
        ),
        isNull,
      );
      expect(
        await library.resolveHandoff(
          PlaybackHandoff.create(series.id, finale.id, 15500, 40000)!,
        ),
        isNull,
      );
      expect(
        await library.resolveHandoff(
          PlaybackHandoff.create('fr-9', finale.id, 15500, 30000)!,
        ),
        isNull,
      );
    },
  );
}
