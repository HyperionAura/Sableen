import 'hongguo_device_rotation.dart';
import 'hongguo_session.dart';
import 'playback_deadline.dart';
import 'playback_source.dart';
import 'src/rust/api/hongguo.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';

/// Resolves one Hongguo episode through the anonymous device API and returns
/// the loopback URL served by the Rust CENC proxy.
///
/// The profile (install identifiers plus guest cookies) is persisted so the
/// same anonymous device is reused. It contains no account credentials.
Future<PlaybackSource> openHongguoMedia(
  Episode episode,
  PlaybackRequest request, {
  required Future<String> Function(Uri) route,
}) async {
  final apiRoute = await route(hongguoOrigin);
  request.checkActive();
  final resolution = await withHongguoDeviceRotation<HongguoPlayback>(
    isLimited: (error) =>
        !request.warmup && request.active() && isHongguoIdentityLimited(error),
    isCancelled: (error) => error is StateError,
    attempt: () => _resolveHongguoPlayback(episode, request, apiRoute),
    rotate: () => _rotateHongguoDevice(request, apiRoute),
  );
  PlaybackSource source(String url) => PlaybackSource(
    url,
    qualities: resolution.qualities,
    selected: resolution.selected,
    bytes: resolution.bytes,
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

Future<HongguoPlayback> _resolveHongguoPlayback(
  Episode episode,
  PlaybackRequest request,
  String apiRoute,
) => hongguoSession.run<HongguoPlayback>((profile) {
  request.checkActive();
  return resolveHongguoPlayback(
    profileJson: profile,
    episodeId: episode.id,
    proxyRoute: apiRoute,
    preferredShortEdge: request.shortEdge,
  ).withPlaybackDeadline(
    const Duration(seconds: 75),
    (lateResult) => discardHongguoPlayback(token: lateResult.token),
  );
}, (value) => value.profileJson);

Future<void> _rotateHongguoDevice(
  PlaybackRequest request,
  String apiRoute,
) async {
  request.checkActive();
  await hongguoSession.run<String>((profile) {
    request.checkActive();
    return rotateHongguoProfile(
      profileJson: profile,
      proxyRoute: apiRoute,
    ).timeout(const Duration(seconds: 30));
  }, (value) => value);
  request.checkActive();
}

Future<void> _releaseLateMedia(HongguoMedia media) {
  final token = media.retryToken;
  return token == null
      ? closeCencPlayback(url: media.url)
      : discardHongguoPlayback(token: token);
}

/// Forgets the current anonymous installation. The next playback registers a
/// fresh device.
Future<void> resetHongguoProfile() => hongguoSession.reset();
