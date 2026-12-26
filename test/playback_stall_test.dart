import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/playback_stall.dart';

void main() {
  test('a growing buffer cannot hide a stationary playhead indefinitely', () {
    final stall = PlaybackStall();
    StallAction tick(int time) => stall.observe(
      Duration(seconds: time),
      const Duration(seconds: 8),
      Duration(seconds: 8 + time),
      waitingForData: true,
    );
    for (var second = 0; second < 30; second++) {
      expect(tick(second), StallAction.wait);
    }
    expect(tick(30), StallAction.reopen);
    expect(tick(65), StallAction.wait);
  });

  test(
    'source cooldown and decoder recovery have separate bounded budgets',
    () {
      final stall = PlaybackStall();
      const delay = Duration(seconds: 5);
      expect(stall.requestSourceRetry(Duration.zero), isFalse);
      expect(stall.requestSourceRetry(const Duration(seconds: 121)), isFalse);
      expect(stall.requestRetry(), StallAction.reopen);
      expect(stall.requestRetry(), StallAction.reopen);
      expect(stall.requestSourceRetry(delay), isTrue);
      expect(stall.requestSourceRetry(delay), isFalse);
      expect(stall.requestRetry(), StallAction.stop);
      for (var second = 0; second <= 20; second++) {
        final now = Duration(seconds: second);
        stall.observe(now, now, now + delay, waitingForData: false);
        if (second < 20) expect(stall.requestSourceRetry(delay), isFalse);
      }
      expect(stall.requestSourceRetry(const Duration(seconds: 120)), isTrue);
      expect(stall.retries, 0);
    },
  );

  test('buffer growth and playhead movement restart the stall deadline', () {
    final stall = PlaybackStall();
    StallAction tick(
      int time,
      int position,
      int buffer, {
      bool waiting = true,
    }) => stall.observe(
      Duration(seconds: time),
      Duration(seconds: position),
      Duration(seconds: buffer),
      waitingForData: waiting,
    );

    expect(tick(0, 0, 0), StallAction.wait);
    expect(tick(12, 0, 2), StallAction.wait);
    expect(tick(23, 1, 2), StallAction.wait);
    expect(tick(37, 1, 1), StallAction.wait);
    expect(tick(39, 1, 2), StallAction.reopen);

    stall.suspend();
    expect(tick(40, 1, 2, waiting: false), StallAction.wait);
    expect(tick(48, 1, 8, waiting: false), StallAction.reopen);
  });

  test('pause and seek reset the deadline and retries are bounded', () {
    final stall = PlaybackStall();
    StallAction tick(int time) => stall.observe(
      Duration(seconds: time),
      Duration.zero,
      Duration.zero,
      waitingForData: false,
    );

    expect(tick(0), StallAction.wait);
    stall.suspend();
    expect(tick(60), StallAction.wait);
    expect(tick(68), StallAction.reopen);
    expect(tick(70), StallAction.wait);
    expect(tick(78), StallAction.reopen);
    expect(tick(80), StallAction.wait);
    expect(tick(88), StallAction.stop);
  });

  test('a later outage gets a fresh budget only after sustained playback', () {
    final stall = PlaybackStall();
    void tick(int second, {bool waiting = false}) => stall.observe(
      Duration(seconds: second),
      Duration(seconds: second + 20),
      Duration(seconds: second + 25),
      waitingForData: waiting,
    );
    expect(stall.requestRetry(), StallAction.reopen);
    for (var t = 0; t <= 15; t++) {
      tick(t);
    }
    stall.suspend();
    for (var t = 45; t <= 60; t++) {
      tick(t);
    }
    expect(stall.requestRetry(), StallAction.reopen);
    for (var t = 61; t <= 95; t++) {
      tick(t, waiting: true);
    }
    expect(stall.retries, 2);
    for (var t = 96; t <= 116; t++) {
      tick(t);
    }
    expect(stall.retries, 0);
    expect(stall.requestRetry(), StallAction.reopen);
    expect(stall.retryDelay, const Duration(seconds: 1));
  });
}
