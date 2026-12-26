import 'hongguo_device_rotation.dart';
import 'hongguo_session.dart';
import 'playback_deadline.dart';
import 'playback_source.dart';
import 'src/rust/api/hongguo.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';

Future<PlaybackSource> openHongguoMedia(
  Episode episode,
  PlaybackRequest request, {
  required Future<String> Function(Uri) route,
}) async {
  final apiRoute = await route(hongguoOrigin);
  request.checkActive();
  String? profile;
  final resolution = await withHongguoDeviceRotation<HongguoPlayback>(
    isLimited: (error) =>
        profile != null &&
        !request.prefetch &&
        !request.warmup &&
        request.active() &&
        shouldRotateHongguoGuest(error),
    isCancelled: (error) => error is StateError,
    attempt: () async {
      request.checkActive();
      const limit = Duration(seconds: 75);
      final clock = Stopwatch()..start();
      final current = profile ??= await loadHongguoProfile(apiRoute)
          .timeout(limit);
      request.checkActive();
      return resolveHongguoPlayback(
        profileJson: current,
        episodeId: episode.id,
        proxyRoute: apiRoute,
        preferredShortEdge: request.shortEdge,
      ).withPlaybackDeadline(
        limit - clock.elapsed,
        (lateResult) => discardHongguoPlayback(token: lateResult.token),
      );
    },
    rotate: () async {
      request.checkActive();
      profile = await hongguoSession
          .rotate(profile!, (previous) {
            return rotateHongguoProfile(
              profileJson: previous,
              proxyRoute: apiRoute,
            );
          })
          .timeout(const Duration(seconds: 30));
      request.checkActive();
    },
  );
  PlaybackSource source(String url) => PlaybackSource(
    url,
    qualities: resolution.qualities,
    selected: resolution.selected,
    bytes: resolution.bytes,
    publishedMs: resolution.durationMs,
  );
  var token = resolution.token;
  try {
    request.checkActive();
    if (request.exact && resolution.selected != request.shortEdge) {
      throw const FormatException('Selected resolution is no longer available');
    }
    if (!resolution.encrypted) return source(resolution.streamUrl);
    var address = resolution.streamUrl;
    const limit = Duration(seconds: 30);
    final clock = Stopwatch()..start();
    while (true) {
      request.checkActive();
      final mediaRoute = await route(Uri.parse(address))
          .timeout(limit - clock.elapsed);
      request.checkActive();
      final media = await startHongguoPlayback(
        token: token,
        proxyRoute: mediaRoute,
      ).withPlaybackDeadline(limit - clock.elapsed, _releaseLateMedia);
      token = media.retryToken ?? '';
      if (token.isEmpty) return source(media.url);
      // A same-rendition mirror or validated CDN redirect has its own route.
      // Neither extends the original deadline.
      address = media.url;
    }
  } finally {
    if (token.isNotEmpty) await discardHongguoPlayback(token: token);
  }
}

Future<void> _releaseLateMedia(HongguoMedia media) {
  final token = media.retryToken;
  return token == null
      ? closeCencPlayback(url: media.url)
      : discardHongguoPlayback(token: token);
}

Future<void> resetHongguoProfile() => hongguoSession.reset();
