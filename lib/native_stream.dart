import 'dart:io';

import 'package:native_proxy_resolver/native_proxy_resolver.dart';

import 'episode_media.dart';
import 'hongguo_playback.dart';
import 'hongguo_public.dart';
import 'hongguo_session.dart';
import 'playback_deadline.dart';
import 'playback_source.dart';
import 'publisher_stream.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';
import 'src/rust/api/theater.dart';

final _routes = <Uri, Future<String>>{};

Future<String> systemMediaRoute(Uri uri) => _routes.putIfAbsent(
  uri,
  () => _resolveRoute(uri).whenComplete(() {
    _routes.remove(uri);
  }),
);

Future<String> _resolveRoute(Uri uri) async {
  final result = await SystemProxy.resolveDetailed(uri)
      .timeout(const Duration(seconds: 12));
  if (result.error != null &&
      result.entries.every((e) => e.isDirect) &&
      (result.source == ProxySource.unknown ||
          result.source == ProxySource.pac ||
          result.pacUrl != null && result.source != ProxySource.manual)) {
    throw HttpException('System proxy unavailable (${result.source.name})');
  }
  if (!result.entries.any((e) => e.isSupportedByDartIo)) {
    throw const HttpException('Unsupported system proxy');
  }
  return result.toFindProxyString();
}

Future<PlaybackSource?> prepareCencPlayback(
  Episode episode,
  String? local,
  PlaybackRequest request,
) async {
  final appStream = local == null && episode.needsHongguoAppStream;
  if (appStream) {
    final published = request.publication;
    final tryWebsite =
        !request.exact && episode.url.isEmpty && published != null;
    if (tryWebsite && published.number == 1) {
      final video = await hongguoPublicPages.find(
        episode.id,
        request,
        systemMediaRoute,
      );
      if (video != null) return video;
    }
    if (request.publicOnly) return null;
    try {
      return await openHongguoMedia(episode, request, route: systemMediaRoute);
    } catch (error) {
      final unavailable = isPlaybackSourceUnavailable(error);
      final cause = hongguoBackoff(error)?.cause;
      if (tryWebsite &&
          published.number > 1 &&
          !request.prefetch &&
          (unavailable ||
              cause == HongguoBackoff.empty ||
              cause == HongguoBackoff.local)) {
        final video = await hongguoPublicPages.find(
          episode.id,
          request,
          systemMediaRoute,
        );
        if (video != null) return video;
      }
      if (!request.allowPreview ||
          request.exact ||
          !episode.isPreview ||
          episode.url.isEmpty ||
          !(unavailable || isHongguoIdentityLimited(error))) {
        rethrow;
      }
      request.checkActive();
    }
  }
  final license = episode.clearKeyUrl;
  if (license == null) {
    return appStream ? PlaybackSource(episode.url, preview: true) : null;
  }
  final size = episode.bytes;
  if (size == null || size <= 0) {
    throw const FormatException('Missing CENC file size');
  }
  final (mediaRoute, licenseRoute) = await (
    local == null
        ? systemMediaRoute(Uri.parse(episode.url))
        : Future.value('DIRECT'),
    systemMediaRoute(Uri.parse(license)),
  ).wait;
  request.checkActive();
  final url =
      await openLicensedCencPlayback(
        source: local ?? episode.url,
        size: size,
        licenseUrl: license,
        mediaRoute: mediaRoute,
        licenseRoute: licenseRoute,
      ).withPlaybackDeadline(
        const Duration(seconds: 30),
        (url) => closeCencPlayback(url: url),
      );
  return PlaybackSource(url, preview: appStream);
}

typedef PublisherPlaylist = ({
  Uri uri,
  List<PublisherSegment> segments,
  String proxy,
});
final _playlists = <(String, int?), Future<PublisherPlaylist>>{};

Future<String> mediaUrl(Episode episode) async => isPublisherEpisode(episode)
    ? (await resolvePlaylist(episode)).uri.toString()
    : episode.url;

Future<PublisherPlaylist> resolvePlaylist(Episode episode) {
  // A prefetch can still be resolving when the viewer skips to the episode.
  final key = (episode.url, episode.durationMs);
  return _playlists.putIfAbsent(
    key,
    () => _playlistUrl(episode).whenComplete(() {
      _playlists.remove(key);
    }),
  );
}

Future<PublisherPlaylist> _playlistUrl(Episode episode) async {
  final proxy = await systemMediaRoute(Uri.parse(episode.url));
  final playlist = await publisherPlaylist(proxy, episode);
  final route = await systemMediaRoute(playlist);
  final segments = await publisherSegments(
    route,
    playlist,
    episode.durationMs!,
  );
  return (uri: playlist, segments: segments, proxy: route);
}
