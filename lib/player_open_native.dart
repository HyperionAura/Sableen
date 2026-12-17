import 'package:media_kit/media_kit.dart';

import 'native_stream.dart';
import 'player_open.dart' show playbackDemuxBackBytes;

/// media_kit 1.2.6 enables an on-disk demux cache and opens even a single URI
/// via a temporary playlist. Submit this track directly to libmpv.
Future<void> openPlayerMedia(
  Player player,
  Media media, {
  required bool play,
  required bool Function() active,
  required bool loopbackMp4,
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
    await native.setProperty('cache-on-disk', 'no');
    if (await native.getProperty('cache-on-disk') != 'no') {
      throw StateError('The decoder could not disable its disk cache');
    }
    // Keep enough history for short seeks without mirroring the entire forward buffer.
    await native.setProperty(
      'demuxer-max-back-bytes',
      '$playbackDemuxBackBytes',
    );
    if (native.state.playlist.medias.isNotEmpty) {
      await native.stop(synchronized: false);
    }
    await native.pause(synchronized: false);
    await native.setProperty(
      'http-proxy',
      route.startsWith('PROXY ') ? 'http://${route.substring(6)}' : '',
    );
    // The Rust proxy must be able to close a partial MP4 response on a read
    // error. Configure the HTTP protocol before libmpv opens the stream.
    await native.command([
      'change-list',
      'stream-lavf-o',
      loopbackMp4 ? 'add' : 'remove',
      loopbackMp4 ? 'multiple_requests=0' : 'multiple_requests',
    ]);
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
