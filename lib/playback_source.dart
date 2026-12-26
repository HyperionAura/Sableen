import 'dart:math' as math;

import 'episode_media.dart';
import 'src/rust/api/hongguo.dart';

const defaultPlaybackShortEdge = 540;

class PlaybackSourceUnavailable implements Exception {
  const PlaybackSourceUnavailable();
}

class PlaybackRequestDenied implements Exception {
  const PlaybackRequestDenied();
}

bool isPlaybackRequestDenied(Object error) =>
    error is PlaybackRequestDenied ||
    error == 'publisher range HTTP 401' ||
    error == 'publisher range HTTP 403' ||
    error == 'publisher range HTTP 429' ||
    error == 'publisher range backoff' ||
    error == 'Hongguo playback HTTP 401' ||
    error == 'Hongguo playback HTTP 403';

bool isPlaybackSourceUnavailable(Object error) =>
    error is PlaybackSourceUnavailable ||
    error is String &&
        (error == 'empty playback URL' ||
            error.startsWith('NO_COMPATIBLE_RENDITION:'));

/// A manual switch must resolve exactly. A new episode can use a lower tier.
class PlaybackRequest {
  const PlaybackRequest(
    this.active, {
    this.shortEdge = defaultPlaybackShortEdge,
    this.exact = false,
    this.allowPreview = false,
    this.warmup = false,
    this.prefetch = false,
    this.publication,
    this.publicOnly = false,
    this.onEpisodePage,
  });

  final bool Function() active;
  final int shortEdge;
  final bool exact;
  final bool allowPreview;
  final bool warmup;
  final bool prefetch;
  final HongguoPublication? publication;
  final bool publicOnly;
  final void Function(Uri)? onEpisodePage;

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
    this.publicVideo = false,
    this.publishedMs,
  });

  final String url;
  final List<HongguoQuality> qualities;
  final int selected;
  final int? bytes;
  final bool preview;
  final bool publicVideo;
  final int? publishedMs;

  /// Pick a rendition advertised for this episode, regardless of list order.
  /// This is a temporary recovery choice, separate from the viewer's setting.
  int? get lowerShortEdge {
    int? next;
    for (final quality in qualities) {
      final edge = math.min(quality.width, quality.height);
      if (edge > 0 && edge < selected && (next == null || edge > next)) {
        next = edge;
      }
    }
    return next;
  }
}
