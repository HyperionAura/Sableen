import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

import 'episode_media.dart';
import 'native_stream.dart';
import 'playback_deadline.dart';
import 'playback_prefetch.dart';
import 'playback_source.dart';
import 'publisher_stream.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';

// The native player would otherwise download the same remote manifest that
// was just parsed and validated. Serve its segments on demand without a cache.
Future<BufferedMedia?> openPublisherStream(
  Episode episode,
  bool Function() active,
) async {
  if (!isPublisherEpisode(episode)) return null;
  final playlist = await resolvePlaylist(episode);
  if (!active()) return null;
  return BufferedPlaylist.stream(playlist);
}

Future<BufferedMedia?> prepareAhead(
  Episode episode,
  PlaybackRequest request,
  Future<PlaybackSource?> Function(Episode, String?, PlaybackRequest) open,
) async {
  if (episode.url.startsWith('asset:')) return null;
  final directory = await getTemporaryDirectory();
  request.checkActive();
  if (isPublisherEpisode(episode) &&
      !episode.needsHongguoAppStream &&
      episode.clearKeyUrl == null) {
    final playlist = await resolvePlaylist(episode);
    request.checkActive();
    return BufferedPlaylist.open(playlist, directory, episode.bytes!);
  }
  var source = await open(episode, null, request);
  final uri = Uri.parse(source?.url ?? episode.url);
  if (uri.isScheme('https')) {
    final size = source?.bytes ?? episode.bytes;
    if (size == null || size <= 0) return null;
    final route = await systemMediaRoute(uri);
    request.checkActive();
    source = PlaybackSource(
      await openProgressivePlayback(
        source: uri.toString(),
        size: size,
        proxyRoute: route,
      ).withPlaybackDeadline(
        const Duration(seconds: 30),
        (url) => closeCencPlayback(url: url),
      ),
      selected: source?.selected ?? 0,
      qualities: source?.qualities ?? const [],
      bytes: size,
    );
  }
  if (source == null) return null;
  return _BufferedMovie(source, directory.path);
}

class _BufferedMovie implements BufferedMedia {
  _BufferedMovie(this.source, this.directory);
  @override
  final PlaybackSource source;
  final String directory;
  @override
  String get url => source.url;
  @override
  Future<bool> fill(int percent, {bool warmup = false}) =>
      prefetchPlaybackBlock(url: url, directory: directory, percent: percent);
  @override
  Future<void> close() => closeCencPlayback(url: url);
}

/// Only complete, validated transport streams are exposed to the demuxer.
/// Signed URLs stay in memory and the loopback server accepts no input URLs.
class BufferedPlaylist implements BufferedMedia {
  BufferedPlaylist._(this.playlist, this._root, this._server, this._limit) {
    _client.findProxy = (_) => playlist.proxy;
    _server.listen(_serve);
  }

  static Future<BufferedPlaylist> stream(PublisherPlaylist playlist) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return BufferedPlaylist._(playlist, null, server, 0);
  }

  static Future<BufferedPlaylist> open(
    PublisherPlaylist playlist,
    Directory directory,
    int size,
  ) async {
    final root = await directory.createTemp('sableen-hls-');
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      return BufferedPlaylist._(playlist, root, server, min(size, 64 << 20));
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  final PublisherPlaylist playlist;
  final Directory? _root;
  final HttpServer _server;
  final int _limit;
  static const _timeout = Duration(seconds: 12);
  final _client = HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = _timeout;
  final _random = Random.secure();
  late final _path =
      '/${base64Url.encode(List.generate(18, (_) => _random.nextInt(256)))}/';
  late final _total = playlist.segments.fold<double>(
    0,
    (t, s) => t + s.seconds,
  );
  final _files = <({File file, int bytes})>[];
  late final _manifestBytes = utf8.encode(_manifest());
  Future<bool>? _writing;
  int _bytes = 0;
  double _seconds = 0;
  bool _full = false;
  bool _closed = false;

  @override
  PlaybackSource? get source => null;
  String get _manifestName => _root == null ? 'stream.m3u8' : 'index.m3u8';
  @override
  String get url => 'http://127.0.0.1:${_server.port}$_path$_manifestName';

  Future<HttpClientResponse> _fetch(int index) async {
    final request = await _client
        .getUrl(Uri.parse(playlist.segments[index].url))
        .timeout(_timeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    final response = await request.close().timeout(_timeout);
    final encoding = response.headers.value('content-encoding')?.toLowerCase();
    if (response.statusCode != HttpStatus.ok ||
        encoding != null && encoding != 'identity') {
      await response.listen(null).cancel();
      throw const HttpException('Invalid segment response');
    }
    return response;
  }

  @override
  Future<bool> fill(int percent, {bool warmup = false}) =>
      _writing ??= _fill(percent, warmup).whenComplete(() => _writing = null);

  Future<bool> _fill(int percent, bool warmup) async {
    final target = _total * percent / 100;
    if (_root == null ||
        _closed ||
        _full ||
        _seconds >= target ||
        _bytes >= _limit) {
      return true;
    }
    final index = _files.length;
    final remaining = warmup ? min(_limit - _bytes, 4 << 20) : _limit - _bytes;
    final file = File('${_root.path}/$index.ts');
    final output = await file.open(mode: FileMode.write);
    var length = 0;
    var complete = false;
    try {
      final response = await _fetch(index);
      if (response.contentLength > remaining) {
        _full = !warmup;
        await response.listen(null).cancel();
        return _full;
      }
      await for (final bytes in response.timeout(_timeout)) {
        if (_closed) return true;
        if (length + bytes.length > remaining) {
          _full = !warmup;
          return _full;
        }
        if (length == 0 && bytes.isNotEmpty && bytes.first != 0x47) {
          throw const FormatException('Invalid transport stream');
        }
        await output.writeFrom(bytes);
        length += bytes.length;
      }
      if (length == 0 ||
          length % 188 != 0 ||
          response.contentLength >= 0 && response.contentLength != length) {
        throw const FormatException('Incomplete transport stream');
      }
      complete = true;
    } finally {
      await output.close();
      if (!complete && await file.exists()) await file.delete();
    }
    _files.add((file: file, bytes: length));
    _bytes += length;
    _seconds += playlist.segments[index].seconds;
    return _seconds >= target;
  }

  String _manifest() {
    final duration = playlist.segments.map((s) => s.seconds.ceil()).reduce(max);
    return [
      '#EXTM3U',
      '#EXT-X-VERSION:3',
      '#EXT-X-TARGETDURATION:$duration',
      '#EXT-X-MEDIA-SEQUENCE:0',
      for (final (i, segment) in playlist.segments.indexed) ...[
        '#EXTINF:${segment.seconds.toStringAsFixed(6)},',
        '$i.ts',
      ],
      '#EXT-X-ENDLIST',
      '',
    ].join('\n');
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    try {
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      final path = request.uri.path;
      if (_closed ||
          request.headers.host != InternetAddress.loopbackIPv4.address ||
          request.headers.port != _server.port ||
          request.uri.hasQuery ||
          !path.startsWith(_path) ||
          !const {'GET', 'HEAD'}.contains(request.method)) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final name = path.substring(_path.length);
      if (name == _manifestName) {
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.contentLength = _manifestBytes.length;
        if (request.method == 'GET') response.add(_manifestBytes);
        return;
      }
      final index = int.tryParse(name.split('.').first);
      if (index == null ||
          index < 0 ||
          index >= playlist.segments.length ||
          name != '$index.ts') {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      response.headers.contentType = ContentType('video', 'mp2t');
      // Autoplay may arrive during the final write of this very segment.
      // Join that request without waiting on unrelated segments or targets.
      final pending = _writing;
      if (index == _files.length && pending != null) {
        try {
          await pending.timeout(const Duration(seconds: 2));
        } catch (_) {
          // An incomplete segment is never published. Retry on demand below.
        }
      }
      final cached = index < _files.length ? _files[index] : null;
      if (cached != null && await cached.file.exists()) {
        response.contentLength = cached.bytes;
        if (request.method == 'GET') {
          await response.addStream(cached.file.openRead());
        }
      } else {
        final upstream = await _fetch(index);
        response.contentLength = upstream.contentLength;
        if (request.method == 'GET') {
          await response.addStream(upstream.timeout(_timeout));
        } else {
          await upstream.listen(null).cancel();
        }
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } on StateError {
        // A partial body will be rejected by the demuxer on disconnect.
      }
    } finally {
      try {
        await response.close();
      } catch (_) {
        /* Player disconnected. */
      }
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    _client.close(force: true);
    await _server.close(force: true);
    try {
      await _writing;
    } catch (_) {
      /* A cancelled segment is discarded. */
    }
    try {
      await _root?.delete(recursive: true);
    } on FileSystemException {
      // The OS can reclaim temporary storage during playback. A cleanup
      // failure must not abort the next episode.
    }
  }
}
