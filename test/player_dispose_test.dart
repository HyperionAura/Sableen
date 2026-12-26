import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sableen/player_open.dart';

class _Decoder extends Fake implements NativePlayer {
  final events = <String>[];
  bool idle = false;
  bool failStop = false;

  @override
  Future<void> stop({
    bool open = false,
    bool notify = true,
    bool synchronized = true,
  }) async {
    expectSync(notify, isFalse);
    events.add('stop');
    if (failStop) throw StateError('stop failed');
  }

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    expectSync(property, 'idle-active');
    final state = idle ? 'yes' : 'no';
    events.add(state);
    return state;
  }

  @override
  Future<void> dispose({bool synchronized = true}) async {
    events.add('release');
  }
}

void main() {
  test('mobile buffer budget scales with bitrate and restores on recovery', () {
    const mib = 1 << 20;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(playbackBufferBytes(1 * mib, 90000), 3 * mib);
      expect(playbackBufferBytes(10 * mib, 90000), 4 * mib);
      expect(playbackBufferBytes(10 * mib + 1, 90000), 5 * mib);
      expect(playbackBufferBytes(40 * mib, 90000), 8 * mib);
      expect(playbackBufferBytes(2 * mib, 90000, recovering: true), 8 * mib);
      expect(playbackBufferBytes(2 * mib, 0), 8 * mib);
      expect(playbackBufferBytes(null, null), 8 * mib);
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(playbackBufferBytes(2 * mib, 90000), 16 * mib);
  });

  late _Decoder decoder;
  late Player player;
  setUp(() {
    decoder = _Decoder();
    player = Player(platformPlayer: decoder);
  });

  testWidgets('direct output keeps the surface until mpv is idle', (
    tester,
  ) async {
    final released = disposeVideoPlayer(player, directOutput: true);
    await tester.pump();
    expect(decoder.events, ['stop', 'no']);
    decoder.idle = true;
    await tester.pump(const Duration(milliseconds: 8));
    await released;
    expect(decoder.events, ['stop', 'no', 'yes', 'release']);
  });

  testWidgets('a stalled decoder cannot retain the surface indefinitely', (
    tester,
  ) async {
    final released = disposeVideoPlayer(player, directOutput: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 510));
    expect(decoder.events.last, 'release');
    await released;
    expect(decoder.events.where((e) => e == 'release'), hasLength(1));
  });

  test('a stop error still releases the player', () async {
    decoder.failStop = true;
    await expectLater(
      disposeVideoPlayer(player, directOutput: true),
      throwsStateError,
    );
    expect(decoder.events, ['stop', 'release']);
  });

  test('other renderers retain the default teardown path', () async {
    await disposeVideoPlayer(player, directOutput: false);
    expect(decoder.events, ['release']);
  });
}
