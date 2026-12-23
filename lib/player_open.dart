import 'package:flutter/foundation.dart';

export 'player_open_web.dart'
    if (dart.library.io) 'player_open_native.dart'
    show openPlayerMedia;

bool get _mobilePlayback =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

int get playbackDemuxAheadBytes => (_mobilePlayback ? 8 : 16) << 20;
int get playbackDemuxBackBytes => (_mobilePlayback ? 1 : 4) << 19;

class StreamingWorkerUnavailable implements Exception {
  const StreamingWorkerUnavailable();
}
