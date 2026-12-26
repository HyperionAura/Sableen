import 'package:flutter/foundation.dart';

export 'player_open_web.dart'
    if (dart.library.io) 'player_open_native.dart'
    show disposeVideoPlayer, openPlayerMedia, playerIsIdle;

bool get _mobilePlayback =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

int get playbackDemuxAheadBytes => (_mobilePlayback ? 8 : 16) << 20;
int get playbackDemuxBackBytes => (_mobilePlayback ? 1 : 4) << 19;

/// Budget the 24-second read-ahead plus 50% headroom for bitrate peaks.
/// Unknown streams and decoder recovery retain the full platform allowance.
int playbackBufferBytes(
  int? bytes,
  int? durationMs, {
  bool recovering = false,
}) {
  if (!_mobilePlayback ||
      recovering ||
      bytes == null ||
      bytes <= 0 ||
      durationMs == null ||
      durationMs <= 0) {
    return playbackDemuxAheadBytes;
  }
  const mib = 1 << 20;
  final target = (bytes / durationMs * 36000 / mib).ceil();
  return (target * mib).clamp(3 * mib, playbackDemuxAheadBytes);
}

class StreamingWorkerUnavailable implements Exception {
  const StreamingWorkerUnavailable();
}
