import 'package:media_kit/media_kit.dart';

import 'native_stream.dart';
import 'player_open.dart' show playbackDemuxBackBytes;

final _boundedDemux = Expando<bool>();

/// media_kit 1.2.6 enables an on-disk demux cache and opens even a single URI
/// via a temporary playlist. Submit this track directly to libmpv.
Future<void> openPlayerMedia(
  Player player,
  Media media, {
  required bool play,
  required bool Function() active,
}) async {
  final native = player.platform as NativePlayer;
  final uri = Uri.parse(media.uri);
  final route = uri.isScheme('https')
      ? (await systemMediaRoute(uri))
            .split(';')
            .map((entry) => entry.trim())
            .where((entry) => entry == 'DIRECT' || entry.startsWith('PROXY '))
            .firstOrNull
      : 'DIRECT';
  if (route == null) throw UnsupportedError('No supported media proxy');
  await NativePlayer.lock.synchronized(() async {
    if (!active()) return;
    if (_boundedDemux[native] != true) {
      await native.setProperty('cache-on-disk', 'no');
      await native.setProperty('network-timeout', '12');
      if (await native.getProperty('cache-on-disk') != 'no') {
        throw StateError('The decoder could not disable its disk cache');
      }
      // Keep enough history for short seeks without mirroring the forward buffer.
      await native.setProperty(
        'demuxer-max-back-bytes',
        '$playbackDemuxBackBytes',
      );
      _boundedDemux[native] = true;
    }
    if (!active()) return;
    if (native.state.playlist.medias.isNotEmpty) {
      await native.stop(synchronized: false);
    }
    await native.pause(synchronized: false);
    await native.setProperty(
      'http-proxy',
      route.startsWith('PROXY ') ? 'http://${route.substring(6)}' : '',
    );
    // stop clears the libmpv playlist but retains media_kit’s Dart queue.
    if (!active()) return;
    native.current = [];
    await native.add(media, synchronized: false);
    if (!active()) return;
    if (play) {
      await native.jump(0, synchronized: false);
    } else {
      await native.setProperty('playlist-pos', '0');
    }
  });
}
