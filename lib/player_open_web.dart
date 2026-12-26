import 'dart:js_interop';

import 'package:media_kit/media_kit.dart';
import 'package:web/web.dart' as web;

import 'player_open.dart' show StreamingWorkerUnavailable;

@JS('window.sableenMediaReady')
external JSPromise<JSBoolean> _mediaReady();

Future<bool> playerIsIdle(Player player) async => false;

Future<void> disposeVideoPlayer(Player player, {required bool directOutput}) =>
    player.dispose();

Future<void> openPlayerMedia(
  Player player,
  Media media, {
  required bool play,
  required bool Function() active,
  int? bufferBytes,
  void Function()? onAutoplayMuted,
}) async {
  final uri = Uri.parse(media.uri);
  if (uri.isScheme('http') || uri.isScheme('https')) {
    final ready = await _mediaReady().toDart
        .then((value) => value.toDart)
        .timeout(const Duration(seconds: 5), onTimeout: () => false);
    if (!ready) throw const StreamingWorkerUnavailable();
  }
  if (!active()) return;
  await player.open(media, play: false);
  if (play && active()) {
    _play(player.platform as WebPlayer, active, onAutoplayMuted).ignore();
  }
}

Future<void> _play(
  WebPlayer player,
  bool Function() active,
  void Function()? onAutoplayMuted,
) async {
  // The native WebPlayer stub used by the analyzer omits the web element.
  final element = (player as dynamic).element as web.HTMLVideoElement;
  try {
    await element.play().toDart;
  } catch (error) {
    if (!active() ||
        element.muted ||
        (error as web.DOMException).name != 'NotAllowedError') {
      return;
    }
    // Fullscreen and asynchronous source preparation can consume activation.
    // Keep the same source and let the viewer enable sound after startup.
    element.muted = true;
    onAutoplayMuted?.call();
    await element.play().toDart;
  }
}
