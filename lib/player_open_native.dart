import 'package:media_kit/media_kit.dart';

import 'native_stream.dart';
import 'player_open.dart' show playbackDemuxBackBytes;

final _boundedDemux = Expando<int>();

/// A failed network open can return the player to idle without an EOF event.
/// The normal watchdog remains authoritative if the property is unavailable.
Future<bool> playerIsIdle(Player player) async {
  final native = player.platform;
  if (native is! NativePlayer) return false;
  try {
    return await native.getProperty('idle-active') == 'yes';
  } catch (_) {
    return false;
  }
}

/// With mediacodec_embed the decoder writes directly to the Flutter surface.
/// mpv can acknowledge stop before unloading the video. Keep the surface alive
/// until mpv is idle, with a bounded wait if a broken stream never unloads.
Future<void> disposeVideoPlayer(
  Player player, {
  required bool directOutput,
}) async {
  final native = player.platform;
  try {
    if (directOutput && native is NativePlayer) {
      await native.stop(notify: false);
      for (var ms = 8; ms <= 256; ms *= 2) {
        if (await native.getProperty('idle-active') != 'no') break;
        await Future<void>.delayed(Duration(milliseconds: ms));
      }
    }
  } finally {
    await player.dispose();
  }
}

/// media_kit 1.2.6 enables an on-disk demux cache and opens even a single URI
/// via a temporary playlist. Submit this track directly to libmpv.
Future<void> openPlayerMedia(
  Player player,
  Media media, {
  required bool play,
  required bool Function() active,
  int? bufferBytes,
  void Function()? onAutoplayMuted,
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
    if (_boundedDemux[native] == null) {
      await native.setProperty('cache-on-disk', 'no');
      await native.setProperty('network-timeout', '12');
      // Start as soon as the decoder has a frame. After an actual underrun,
      // wait for a useful margin so playback doesn't repeatedly pause.
      await native.setProperty('cache-pause-initial', 'no');
      await native.setProperty('cache-pause-wait', '2');
      await native.setProperty('cache-secs', '24');
      if (await native.getProperty('cache-on-disk') != 'no') {
        throw StateError('The decoder could not disable its disk cache');
      }
      // Keep enough history for short seeks without mirroring the forward buffer.
      await native.setProperty(
        'demuxer-max-back-bytes',
        '$playbackDemuxBackBytes',
      );
      _boundedDemux[native] = native.configuration.bufferSize;
    }
    if (!active()) return;
    if (native.state.playlist.medias.isNotEmpty) {
      await native.stop(synchronized: false);
    }
    final budget = bufferBytes ?? native.configuration.bufferSize;
    if (_boundedDemux[native] != budget) {
      await native.setProperty('demuxer-max-bytes', '$budget');
      _boundedDemux[native] = budget;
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
