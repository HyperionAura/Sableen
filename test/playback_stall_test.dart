import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/playback_stall.dart';

void main() {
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
}
