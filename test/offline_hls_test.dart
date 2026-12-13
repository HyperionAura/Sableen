import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/offline_hls.dart';

// Only packet headers are needed to exercise the index. The two presentation
// timestamps are 1.520 and 11.520 seconds on the MPEG 90 kHz clock.
Uint8List packet(String header) {
  final bytes = Uint8List(188);
  for (var i = 0; i < header.length; i += 2) {
    bytes[i ~/ 2] = int.parse(header.substring(i, i + 2), radix: 16);
  }
  return bytes;
}

void main() {
  final pat = packet('474000100000b00d0001c100000001f0002ab104b2');
  final pmt = packet('475000100002b0170001c10000e100f0001be100f0000fe101f000');
  final video = packet(
    '47410030075000007b0c7e00000001e0000080c00a3100092cc1110007d861',
  );
  final next = packet(
    '474100390750000758dc7e00000001e0000080c00a31003fa40111003e4fa1',
  );
  final audio = packet('474101300140000001c000008080052100092cc1');
  final data = Uint8List.fromList([
    ...pat,
    ...pmt,
    ...video,
    ...audio,
    ...pat,
    ...pmt,
    ...next,
  ]);
  final hash = sha256.convert(data).toString();

  test(
    'Offline HLS covers the verified bytes once across chunk boundaries',
    () {
      for (final chunk in [1, 187, 188, 191, 567, data.length]) {
        final index = OfflineHlsIndex();
        for (var pos = 0; pos < data.length; pos += chunk) {
          final part = Uint8List.sublistView(
            data,
            pos,
            (pos + chunk).clamp(0, data.length),
          );
          expect(index.add(part), same(part));
        }
        expect(
          index.playlist(hash, 13540),
          '#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-TARGETDURATION:10\n'
          '#EXTINF:10.000,\n#EXT-X-BYTERANGE:752@0\n$hash.ts\n'
          '#EXTINF:3.540,\n#EXT-X-BYTERANGE:564@752\n$hash.ts\n'
          '#EXT-X-ENDLIST\n',
        );
      }
      expect(sha256.convert(data).toString(), hash);
    },
  );

  test('Invalid framing or timing cannot create a playback playlist', () {
    for (final bytes in [
      data.sublist(1),
      data.sublist(0, data.length - 1),
      [...pat, ...audio],
      [...video, ...pat, ...next],
      [...pat, ...video, ...pat, ...video],
      [...pat, ...next, ...pat, ...video],
    ]) {
      expect((OfflineHlsIndex()..add(bytes)).playlist(hash, 13540), isNull);
    }
    final index = OfflineHlsIndex()..add(data);
    expect(index.playlist(hash, 10000), isNull);
    expect(index.playlist('../$hash', 13540), isNull);
    expect(index.playlist('$hash\nhttps://example.org', 13540), isNull);
  });
}
