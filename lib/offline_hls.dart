import 'dart:math' as math;
import 'dart:typed_data';

/// Index the random access points of a continuous H.264 transport stream while
/// hashing it. Seeking the concatenated TS directly can skip the only keyframe
/// in a segment, leaving MediaCodec waiting for a reference frame.
class OfflineHlsIndex {
  static const _packetSize = 188;
  final _tail = Uint8List(_packetSize);
  final _points = <({int offset, int ms})>[];
  int _pending = 0;
  int _offset = 0;
  int _pat = -1;
  int? _firstPts;
  bool _invalid = false;

  /// Pass the original chunk to SHA-256 without copying the video payload.
  List<int> add(List<int> bytes) {
    if (_invalid) return bytes;
    var pos = 0;
    if (_pending != 0) {
      pos = math.min(bytes.length, _packetSize - _pending);
      _tail.setRange(_pending, _pending + pos, bytes);
      _pending += pos;
      if (_pending < _packetSize) return bytes;
      _packet(_tail, 0);
      _pending = 0;
    }
    while (pos + _packetSize <= bytes.length && !_invalid) {
      _packet(bytes, pos);
      pos += _packetSize;
    }
    if (!_invalid && pos < bytes.length) {
      _pending = bytes.length - pos;
      _tail.setRange(0, _pending, bytes, pos);
    }
    return bytes;
  }

  void _packet(List<int> data, int start) {
    final offset = _offset;
    _offset += _packetSize;
    if (data[start] != 0x47 || data[start + 1] & 0x80 != 0) {
      _invalid = true;
      return;
    }
    if (data[start + 1] & 0x40 == 0) return;
    // Include the program association and map tables before the video PES.
    if (data[start + 1] & 0x1f == 0 && data[start + 2] == 0) {
      _pat = offset;
      return;
    }
    final adaptation = data[start + 4];
    if (data[start + 3] & 0x30 != 0x30 ||
        adaptation == 0 ||
        data[start + 5] & 0x40 == 0) {
      return;
    }
    final pes = start + 5 + adaptation;
    if (pes + 14 > start + _packetSize ||
        data[pes] != 0 ||
        data[pes + 1] != 0 ||
        data[pes + 2] != 1 ||
        data[pes + 3] & 0xf0 != 0xe0 ||
        data[pes + 7] & 0x80 == 0 ||
        data[pes + 8] < 5) {
      return;
    }
    // 33-bit PTS at 90 kHz, with a marker bit in every other byte.
    final pts =
        ((data[pes + 9] & 14) << 29) |
        (data[pes + 10] << 22) |
        ((data[pes + 11] & 254) << 14) |
        (data[pes + 12] << 7) |
        (data[pes + 13] >> 1);
    _firstPts ??= pts;
    final ms = (((pts - _firstPts!) & 0x1ffffffff) / 90).round();
    if (_pat < 0 ||
        _points.length >= 512 ||
        _points.isNotEmpty &&
            (_pat <= _points.last.offset || ms <= _points.last.ms)) {
      _invalid = true;
      return;
    }
    _points.add((offset: _points.isEmpty ? 0 : _pat, ms: ms));
    _pat = -1;
  }

  /// Only the verified sibling file is visible to the local HLS demuxer.
  String? playlist(String hash, int durationMs) {
    if (_invalid ||
        _pending != 0 ||
        _points.isEmpty ||
        durationMs <= _points.last.ms ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      return null;
    }
    final segments = StringBuffer();
    var longest = 0;
    for (final (i, point) in _points.indexed) {
      final next = i + 1 < _points.length
          ? _points[i + 1]
          : (offset: _offset, ms: durationMs);
      final duration = next.ms - point.ms;
      longest = math.max(longest, duration);
      segments
        ..writeln('#EXTINF:${(duration / 1000).toStringAsFixed(3)},')
        ..writeln(
          '#EXT-X-BYTERANGE:${next.offset - point.offset}@${point.offset}',
        )
        ..writeln('$hash.ts');
    }
    return '#EXTM3U\n#EXT-X-VERSION:4\n'
        '#EXT-X-TARGETDURATION:${(longest / 1000).ceil()}\n'
        '$segments#EXT-X-ENDLIST\n';
  }
}
