import 'src/rust/api/hongguo.dart';

class PlaybackSourceUnavailable implements Exception {
  const PlaybackSourceUnavailable();
}

bool isPlaybackSourceUnavailable(Object error) =>
    error is PlaybackSourceUnavailable ||
    error is String &&
        (error == 'empty playback URL' ||
            error.startsWith('NO_COMPATIBLE_RENDITION:'));

/// A manual switch must resolve exactly. A new episode can use a lower tier.
class PlaybackRequest {
  const PlaybackRequest(
    this.active, {
    this.shortEdge = 0,
    this.exact = false,
    this.allowPreview = false,
    this.warmup = false,
  });

  final bool Function() active;
  final int shortEdge;
  final bool exact;
  final bool allowPreview;
  final bool warmup;

  void checkActive() {
    if (!active()) throw StateError('Playback request superseded');
  }
}

class PlaybackSource {
  const PlaybackSource(
    this.url, {
    this.qualities = const [],
    this.selected = 0,
    this.bytes,
    this.preview = false,
  });

  final String url;
  final List<HongguoQuality> qualities;
  final int selected;
  final int? bytes;
  final bool preview;
}
