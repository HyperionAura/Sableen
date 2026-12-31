import 'dart:math' as math;
import 'dart:ui' show DisplayFeature;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart' show Player;
import 'package:media_kit_video/media_kit_video.dart';

import 'playback_source.dart';
import 'web_video_stub.dart'
    if (dart.library.js_interop) 'web_video.dart'
    as browser;

export 'web_video_stub.dart'
    if (dart.library.js_interop) 'web_video.dart'
    show BrowserVideo;

const displayChannel = OptionalMethodChannel('sableen/display');
const _androidVideoChannel = OptionalMethodChannel(
  'com.alexmercerind/media_kit_video',
);
bool get androidVideo =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<bool> isAndroidEmulator() async =>
    androidVideo &&
    (await _androidVideoChannel.invokeMethod<bool>('Utils.IsEmulator') ??
        false);

/// media_kit_video 2.0.1 normally resizes the SurfaceProducer on the first
/// decoded frame. Doing it while the player is idle avoids reopening MediaCodec
/// and seeking to a transient timestamp when changing renditions.
Future<bool> prepareAndroidSurface(
  Player player,
  PlaybackSource? source,
  String? local,
  bool Function() current,
) async {
  final size = source?.qualities
      .where((q) => math.min(q.width, q.height) == source.selected)
      .firstOrNull;
  // The local byte-range playlist is built only for FlickReels downloads.
  // tool/ci/check_flickreels.py verifies their dimensions at catalog import.
  final transportStream = local?.endsWith('.ts.m3u8') == true;
  final width = size?.width ?? (transportStream ? 1080 : 0);
  final height = size?.height ?? (transportStream ? 1920 : 0);
  if (math.min(width, height) <= 0 ||
      math.max(width, height) > 4096 ||
      width * height > 4096 * 2160) {
    return false;
  }
  final platform = player.platform;
  if (platform == null) return false;
  await platform.waitForVideoControllerInitializationIfAttached;
  final handle = await player.handle;
  if (!current()) return false;
  try {
    await _androidVideoChannel.invokeMethod<void>(
      'VideoOutputManager.SetSurfaceSize',
      {
        'handle': handle.toString(),
        'width': width.toString(),
        'height': height.toString(),
      },
    );
    return true;
  } on PlatformException {
    // Fall back to the controller's normal size detection.
    return false;
  }
}

Future<bool> supportsSmallWindow() async => kIsWeb
    ? browser.supportsPictureInPicture == true
    : await _androidDisplayFlag('supportsPip') == true;

Future<bool?> smallWindowAllowed() => _androidDisplayFlag('isPipAllowed');

Future<bool?> _androidDisplayFlag(String method, [Object? arguments]) async {
  if (!androidVideo) return null;
  try {
    return await displayChannel.invokeMethod<bool>(method, arguments);
  } on PlatformException {
    return null;
  }
}

Future<bool> enterSmallWindow(double ratio) async => kIsWeb
    ? browser.enterPictureInPicture()
    : await _androidDisplayFlag('enterPip', ratio) == true;

void Function() observeBrowserPipExit(void Function() update) =>
    browser.onExitPictureInPicture(update);

bool? get browserFullscreen => browser.inFullscreen;

void Function() observeBrowserFullscreen(void Function() update) =>
    browser.onFullscreenChange(update);

Future<bool> videoInSmallWindow() async {
  if (kIsWeb) return browser.inPictureInPicture;
  return await _androidDisplayFlag('isPip') == true;
}

Future<void> _macWindowChange = Future<void>.value();

bool playbackOnPhone(BuildContext context) {
  if (kIsWeb ||
      !(androidVideo || defaultTargetPlatform == TargetPlatform.iOS)) {
    return false;
  }
  final display = View.of(context).display;
  return display.size.shortestSide / display.devicePixelRatio < 600;
}

/// Keep the full height of a vertical drama and leave the gutters available
/// for the controls. A wider portrait original must also fit without cropping.
double playbackStageWidth(Size viewport, double aspect) {
  if (aspect >= 1 || viewport.isEmpty) return viewport.width;
  final frame = viewport.height * math.max(aspect, 9 / 16);
  return math.min(viewport.width, frame);
}

/// Selects the largest continuous area, keeping a tied pane stable by position.
Rect playbackPane(MediaQueryData data) {
  final viewport = Offset.zero & data.size;
  var selected = Rect.zero;
  var area = 0.0;
  for (final pane in DisplayFeatureSubScreen.subScreensInBounds(
    viewport,
    DisplayFeatureSubScreen.avoidBounds(data),
  )) {
    final candidate = pane.width * pane.height;
    if (candidate > area) {
      selected = pane;
      area = candidate;
    }
  }
  return area > 0 ? selected : viewport;
}

class PlaybackViewport extends StatelessWidget {
  const PlaybackViewport({
    super.key,
    required this.pane,
    required this.rotated,
    required this.child,
  });

  final Rect pane;
  final bool rotated;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final outer = EdgeInsets.fromLTRB(
      pane.left,
      pane.top,
      media.size.width - pane.right,
      media.size.height - pane.bottom,
    );
    final gestures = media.systemGestureInsets - outer;
    final paneMedia = media.removeDisplayFeatures(pane);
    final local = paneMedia.copyWith(
      size: pane.size,
      systemGestureInsets: EdgeInsets.fromLTRB(
        math.max(0, gestures.left),
        math.max(0, gestures.top),
        math.max(0, gestures.right),
        math.max(0, gestures.bottom),
      ),
      displayFeatures: [
        for (final feature in paneMedia.displayFeatures)
          DisplayFeature(
            bounds: feature.bounds.shift(-pane.topLeft),
            type: feature.type,
            state: feature.state,
          ),
      ],
    );
    return Padding(
      padding: outer,
      child: RotatedBox(
        quarterTurns: rotated ? 1 : 0,
        child: MediaQuery(
          data: rotated ? clockwisePlaybackViewport(local) : local,
          child: child,
        ),
      ),
    );
  }
}

/// Gives controls and system insets the same coordinates as a rotated surface.
MediaQueryData clockwisePlaybackViewport(MediaQueryData data) {
  EdgeInsets rotate(EdgeInsets insets) =>
      EdgeInsets.fromLTRB(insets.top, insets.right, insets.bottom, insets.left);
  return data.copyWith(
    size: Size(data.size.height, data.size.width),
    padding: rotate(data.padding),
    viewPadding: rotate(data.viewPadding),
    viewInsets: rotate(data.viewInsets),
    systemGestureInsets: rotate(data.systemGestureInsets),
    displayFeatures: [
      for (final feature in data.displayFeatures)
        DisplayFeature(
          bounds: Rect.fromLTRB(
            feature.bounds.top,
            data.size.width - feature.bounds.right,
            feature.bounds.bottom,
            data.size.width - feature.bounds.left,
          ),
          type: feature.type,
          state: feature.state,
        ),
    ],
  );
}

Future<bool> setPlaybackOrientation({required bool landscape}) async {
  try {
    if (androidVideo) {
      return await displayChannel.invokeMethod<bool>(
            'setPlaybackOrientation',
            landscape ? 'landscape' : 'automatic',
          ) ??
          false;
    }
    await SystemChrome.setPreferredOrientations([
      if (landscape) ...[
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
    ]);
    return true;
  } on PlatformException catch (error) {
    debugPrint('Device orientation request declined: ${error.code}');
    return false;
  }
}

Future<void> setTheaterFullscreen(bool enabled) async {
  if (kIsWeb) {
    if (browser.inFullscreen == enabled) return;
    if (enabled) {
      await defaultEnterNativeFullscreen();
    } else {
      await defaultExitNativeFullscreen();
    }
    if (browser.inFullscreen != enabled) {
      throw PlatformException(code: 'fullscreen-unavailable');
    }
    return;
  }
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    // A second card can open while the first window is still leaving fullscreen.
    _macWindowChange = _macWindowChange.then((_) async {
      try {
        await const MethodChannel('sableen/video')
            .invokeMethod<bool>('setFullscreen', enabled);
      } on PlatformException catch (error) {
        debugPrint('macOS fullscreen request failed: $error');
      }
    });
    return _macWindowChange;
  }
  if (androidVideo || defaultTargetPlatform == TargetPlatform.iOS) {
    await SystemChrome.setEnabledSystemUIMode(
      enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  } else if (enabled) {
    await defaultEnterNativeFullscreen();
  } else {
    await defaultExitNativeFullscreen();
  }
}
