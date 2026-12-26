import 'dart:async';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'download_web_queue.dart' show mediaUrl;
import 'episode_media.dart';
import 'playback_prefetch.dart';
import 'playback_source.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';

Future<BufferedMedia?> openPublisherStream(
  Episode episode,
  bool Function() active,
) async => null;

Future<BufferedMedia?> prepareAhead(
  Episode episode,
  PlaybackRequest request,
  Future<PlaybackSource?> Function(Episode, String?, PlaybackRequest) open,
) async {
  final size = episode.bytes;
  if (episode.hasHongguoPublicVideo ||
      episode.clearKeyUrl != null ||
      size == null ||
      size < 16 ||
      size > 512 << 20 ||
      web.window.navigator.serviceWorker.controller == null) {
    return null;
  }
  final movie = _WebMovie(mediaUrl(episode), size);
  try {
    await movie.index(request);
    return movie;
  } catch (_) {
    await movie.close();
    rethrow;
  }
}

/// Keep bounded Blob slices in the page until handoff. A restarted worker can
/// always serve the original URL using its usual anonymous request policy.
class _WebMovie implements RetainableMedia {
  _WebMovie(this._address, this._size);
  final String _address;
  final int _size;
  static const _block = 512 << 10;
  final _parts = <web.Blob>[];
  int _length = 0;
  late final Uint32List _ends;
  String? _etag;
  bool _used = false;
  bool _attached = false;
  final _controller = web.AbortController();

  Future<web.Blob> _range(int start, int end) async {
    final timer = Timer(const Duration(seconds: 12), () => _controller.abort());
    try {
      final response = await web.window
          .fetch(
            _address.toJS,
            web.RequestInit(
              headers: web.Headers()..set('Range', 'bytes=$start-${end - 1}'),
              signal: _controller.signal,
              credentials: 'omit',
              mode: 'cors',
              cache: 'no-store',
              redirect: 'error',
            ),
          )
          .toDart;
      final tag = response.headers.get('ETag');
      if (response.status != 206 ||
          response.headers.get('Content-Range') !=
              'bytes $start-${end - 1}/$_size' ||
          (_etag != null && tag != _etag)) {
        _controller.abort();
        throw const FormatException('Unsupported media range');
      }
      _etag ??= tag;
      final blob = await response.blob().toDart;
      if (blob.size != end - start) {
        throw const FormatException('Truncated media range');
      }
      return blob;
    } finally {
      timer.cancel();
    }
  }

  Future<void> _append() async {
    final part = await _range(_length, min(_length + _block, _size));
    if (_used) return;
    _parts.add(part);
    _length += part.size;
  }

  Future<void> index(PlaybackRequest request) async {
    await _append();
    final head = (await _parts.first.arrayBuffer().toDart).toDart.asByteData();
    var start = 0;
    for (var i = 0; i < 32 && start + 8 <= _size; i++) {
      request.checkActive();
      final local = start + 8 <= head.lengthInBytes;
      final header = local
          ? head
          : (await (await _range(
              start,
              start + 8,
            )).arrayBuffer().toDart).toDart.asByteData();
      final size = header.getUint32(local ? start : 0);
      if (size < 8 || size > _size - start) break;
      if (header.getUint32(local ? start + 4 : 4) == 0x6d6f6f76) {
        if (size > 4 << 20) break;
        final end = start + size;
        Uint8List moov;
        if (local) {
          while (end > _length) {
            request.checkActive();
            await _append();
          }
          final data = web.Blob(_parts.toJS).slice(start, end);
          moov = (await data.arrayBuffer().toDart).toDart.asUint8List();
        } else {
          moov = (await (await _range(
            start,
            end,
          )).arrayBuffer().toDart).toDart.asUint8List();
        }
        _ends = await mp4PrefixLengths(moov: moov, size: _size);
        return;
      }
      start += size;
    }
    throw const FormatException('Unsupported MP4 layout');
  }

  @override
  Future<bool> fill(int percent, {bool warmup = false}) async {
    final end = min(_ends[percent ~/ 10 - 1], 32 << 20);
    if (!_used && _length < end) await _append();
    return _used || _length >= end;
  }

  @override
  PlaybackSource? get source => null;

  @override
  bool get canRetain => _parts.isNotEmpty;

  @override
  String get url {
    if (!_attached && _parts.isNotEmpty) {
      _attached = true;
      _used = true;
      // The worker starts its tail at the last complete block. Cancel a
      // speculative read of that same range and discard any late result.
      _controller.abort();
      web.window.navigator.serviceWorker.controller?.postMessage(
        {
          'type': 'sableen-prefix',
          'url': _address,
          'size': _size,
          'etag': _etag,
          'data': web.Blob(_parts.toJS),
        }.jsify(),
      );
    }
    return _address;
  }

  @override
  void detach() {
    if (_attached) {
      _attached = false;
      web.window.navigator.serviceWorker.controller?.postMessage(
        {'type': 'sableen-release', 'url': _address}.jsify(),
      );
    }
  }

  @override
  Future<void> close() async {
    detach();
    _controller.abort();
    _parts.clear();
  }
}
