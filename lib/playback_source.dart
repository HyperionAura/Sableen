import 'src/rust/api/hongguo.dart';

/// A manual switch must resolve exactly. A new episode can use a lower tier.
class PlaybackRequest {
  const PlaybackRequest(this.active, {this.shortEdge = 0, this.exact = false});

  final bool Function() active;
  final int shortEdge;
  final bool exact;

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
  });

  final String url;
  final List<HongguoQuality> qualities;
  final int selected;
  final int? bytes;
}
