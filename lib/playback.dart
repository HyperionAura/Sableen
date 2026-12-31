import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'danmaku.dart';
import 'design.dart';
import 'episode_media.dart';
import 'episode_picker.dart';
import 'episode_swipe.dart';
import 'favorite_button.dart';
import 'handoff_sheet.dart';
import 'hongguo_session.dart';
import 'playback_handoff.dart';
import 'startup_recommendations.dart';
import 'library.dart';
import 'offline.dart';
import 'player_open.dart';
import 'player_sheet.dart';
import 'playback_chrome.dart';
import 'playback_labels.dart';
import 'playback_prefetch.dart';
import 'playback_prefetch_web.dart'
    if (dart.library.io) 'playback_prefetch_native.dart';
import 'playback_shortcuts.dart';
import 'playback_source.dart';
import 'playback_stall.dart';
import 'playback_feedback.dart';
import 'playback_window.dart';
import 'preferences.dart';
import 'publisher_stream.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/media.dart';
import 'video_quality.dart';

bool _acceleratedTexture = true;
bool _androidEmulator = false;

Future<void> initializePlayback() async {
  MediaKit.ensureInitialized();
  _androidEmulator = await isAndroidEmulator();
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
    _acceleratedTexture =
        await const MethodChannel('sableen/video')
            .invokeMethod<bool>('supportsAcceleratedTexture') ??
        false;
  }
}

class Theater extends StatefulWidget {
  const Theater({
    super.key,
    required this.library,
    required this.drama,
    required this.initial,
    this.initialFile,
    this.initialPositionMs,
    this.recommendations,
    this.onReceiveHandoff,
    this.preferOffline = false,
    this.openCenc = prepareCencPlayback,
    this.poster,
    this.allowSmallWindow = true,
    this.preferences,
  });
  final Library library;
  final Drama drama;
  final int initial;
  final Episode? initialFile;
  final int? initialPositionMs;
  final StartupRecommendations? recommendations;
  final Future<void> Function(PlaybackHandoff)? onReceiveHandoff;
  final bool preferOffline;
  final Future<PlaybackSource?> Function(Episode, String?, PlaybackRequest)
  openCenc;
  final ImageProvider? poster;
  final bool allowSmallWindow;
  final Preferences? preferences;
  @override
  State<Theater> createState() => _TheaterState();
}

class _TheaterState extends State<Theater> with WidgetsBindingObserver {
  late Player player;
  late Widget videoSurface;
  late bool directOutput;
  final subscriptions = <StreamSubscription<dynamic>>[];
  late final _browserVideo = BrowserVideo();
  final elapsed = Stopwatch();
  final timeline = ValueNotifier(0);
  final playedInSession = <String>{};
  late Drama drama;
  late int index;
  int watched = 0, previous = 0, lastWrite = 0;
  bool watchedSinceSave = false;
  bool opening = true, failed = false, closed = false, completed = false;
  bool mediaOpened = false;
  bool awaitingNetworkStart = false;
  PlaybackIssue? _issue;
  Uri? _episodePage;
  bool _recoveryPaused = false;
  bool _openingVideo = false;
  bool background = false, seeking = false;
  int? _queuedJump;
  Timer? _jumpTimer;
  int? _jumpDirection;
  bool choosingNext = false;
  bool advancePending = false;
  bool showControls = true, smallWindow = false, supportsPip = false;
  bool routeCurrent = true, pausedByUser = false;
  bool landscape = false;
  bool waitingForLandscape = false, requestedNativeLandscape = false;
  int orientationRevision = 0;
  Timer? orientationTimeout;
  bool fill = false;
  bool fullscreen = true;
  bool changingFullscreen = false;
  bool choosingEpisode = false;
  DanmakuSettings danmaku = const DanmakuSettings();
  BufferedMedia? buffered;
  bool _prefetchSuspended = false;
  bool _showOpeningPoster = false;
  bool _canSkipOpening = false;
  EpisodeChoice? _premiere;
  EpisodeChoice? _premiereAfter;
  EpisodeChoice? _thirdPremiere;
  EpisodeChoice? _priorPremiere;
  EpisodeChoice? _following;
  EpisodeChoice? _previousInWindow;
  List<EpisodeChoice> _upcoming = const [];
  Duration? _lastRebuffer;
  late final prefetch = PlaybackPrefetch(
    resolve: widget.library.followingEpisode,
    prepare: (file, request) {
      final selected = _preferredFile(file, request.shortEdge);
      if (!selected.needsHongguoAppStream && hasPlaybackDownload(selected)) {
        return Future.value();
      }
      return prepareAhead(selected, request, widget.openCenc);
    },
    canRun: _canPrefetch,
  );
  Timer? hideControls;
  Timer? stallTimer;
  Timer? retryTimer;
  int? retryPosition;
  bool get retryPending => retryTimer?.isActive == true;
  PlaybackStall stall = PlaybackStall();
  int? _recoveryShortEdge;
  int visibilityChange = 0;
  late final VoidCallback removePipListener;
  late final VoidCallback removeFullscreenListener;
  double? dragging;
  double requested = 0;
  int? pendingStart;
  void Function(int)? _restorePublicPosition;
  String? localSource;
  PlaybackSource? cencSource;
  bool get _usingHongguoPublicVideo =>
      localSource == null && cencSource?.publicVideo == true;
  bool get _playingPublishedCut =>
      _usingHongguoPublicVideo &&
      episode.isPublishedCut(
        player.state.duration.inMilliseconds,
        publishedMs: cencSource?.publishedMs,
      );
  bool get _showingPreview =>
      cencSource?.preview == true && !_playingPublishedCut;
  bool get _missingAndroidVideo =>
      androidVideo &&
      !_androidEmulator &&
      (directOutput || episode.playsHongguoApp) &&
      ((player.state.width ?? 0) <= 0 || (player.state.height ?? 0) <= 0);
  int preferredShortEdge = defaultPlaybackShortEdge;
  bool switchingQuality = false;
  int openRevision = 0;
  late Episode episode;
  late bool _recommendationIntro = widget.recommendations != null;
  late bool _mutedAutoplay = kIsWeb && widget.initialPositionMs != null;
  bool _sharing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    removePipListener = observeBrowserPipExit(_refreshVisibility);
    removeFullscreenListener = observeBrowserFullscreen(_update);
    if (androidVideo) {
      displayChannel.setMethodCallHandler((call) async {
        if (call.method == 'pipChanged' && !closed) {
          smallWindow = call.arguments == true;
          _refreshVisibility();
          _update();
        }
      });
    }
    if (widget.allowSmallWindow) {
      supportsSmallWindow().then((value) {
        supportsPip = value;
        _update();
      });
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    background =
        lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden;
    index = widget.initial;
    drama = widget.drama;
    episode = widget.initialFile ?? drama.episodes[index];
    playedInSession.add(drama.id);
    // MediaCodec can render these muxed streams straight into the Flutter
    // surface. Leave arbitrary files and HLS on the general-purpose GPU path.
    directOutput =
        androidVideo && (_androidEmulator || episode.needsHongguoAppStream);
    _createPlayer();
    unawaited(
      _open(
        index,
        file: widget.initialFile,
        resumeMs: widget.initialPositionMs,
        deferInitialSeek:
            widget.recommendations == null &&
            (widget.initialPositionMs ?? 0) > 0,
      ),
    );
  }

  void _createPlayer() {
    player = Player(
      configuration: PlayerConfiguration(
        bufferSize: playbackDemuxAheadBytes,
        muted: _mutedAutoplay,
        protocolWhitelist: const [
          'http',
          'https',
          'httpproxy',
          'tcp',
          'tls',
          'crypto',
          'file',
        ],
      ),
    );
    final video = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: _acceleratedTexture,
        vo: directOutput ? 'mediacodec_embed' : null,
        hwdec: directOutput ? 'mediacodec' : null,
      ),
    );
    // Keep the texture subtree mounted when geometry, metadata or controls change.
    videoSurface = RepaintBoundary(
      child: kIsWeb
          ? ValueListenableBuilder<int?>(
              valueListenable: video.id,
              builder: (_, id, _) => id == null
                  ? const SizedBox.shrink()
                  : HtmlElementView(
                      viewType: 'com.alexmercerind.media_kit_video.$id',
                      onPlatformViewCreated: _browserVideo.attach,
                    ),
            )
          : Video(
              key: ObjectKey(video),
              controller: video,
              controls: null,
              pauseUponEnteringBackgroundMode: false,
              subtitleViewConfiguration: const SubtitleViewConfiguration(
                visible: false,
              ),
            ),
    );
    subscriptions.addAll([
      player.stream.position.listen(_position),
      player.stream.duration.listen((_) {
        _resumeWhenReady();
        _update();
      }),
      player.stream.width.listen((_) => _update()),
      player.stream.height.listen((_) => _update()),
      player.stream.buffering.listen((waiting) {
        if (waiting &&
            mediaOpened &&
            !opening &&
            !background &&
            !pausedByUser &&
            previous > 0 &&
            !seeking &&
            dragging == null) {
          _lastRebuffer = elapsed.elapsed;
        }
        _watchPlayback();
        _resetEvidence();
        _scheduleControls();
        _update();
      }),
      player.stream.playing.listen((playing) {
        _watchPlayback();
        _scheduleControls();
        _resetEvidence();
        _cadence();
        if (!playing && !opening) _save();
        _update();
      }),
      player.stream.tracks.listen((_) {
        _cadence();
        _update();
      }),
      player.stream.track.listen((_) {
        _cadence();
        _update();
      }),
      player.stream.rate.listen((_) {
        _resetEvidence();
        _cadence();
        _update();
      }),
      player.stream.completed.listen((done) {
        if (!done ||
            closed ||
            opening ||
            completed ||
            failed ||
            !mediaOpened ||
            awaitingNetworkStart) {
          return;
        }
        final duration = player.state.duration.inMilliseconds;
        final position = math.max(
          previous,
          player.state.position.inMilliseconds,
        );
        if ((episode.isFullLength ||
                episode.playsHongguoApp ||
                _usingHongguoPublicVideo) &&
            (!_matchesDuration(duration) || position + 1500 < duration)) {
          _recover();
          return;
        }
        completed = true;
        advancePending = true;
        _save();
        _cadence();
        if (!background) unawaited(_advance());
        _update();
      }),
      if (kIsWeb)
        player.stream.error.listen((_) {
          // Native error events come from mpv logs. Native recovery uses the
          // playhead and end-of-file state so a recoverable read error can pass.
          if (!closed && !opening && mediaOpened && _browserVideo.hasError) {
            _recover();
          }
        }),
    ]);
  }

  void _update() {
    if (mounted && !closed) setState(() {});
  }

  void _recover({
    StallAction? action,
    bool retryable = true,
    bool missingVideo = false,
    Duration? retryAfter,
    PlaybackSource? failedSource,
    bool failedBuffered = false,
  }) {
    if (closed || failed || completed) return;
    failed = true;
    if (missingVideo) _issue = PlaybackIssue.missingVideo;
    retryPosition = _restorePublicPosition != null && previous == 0
        ? null
        : pendingStart ?? previous;
    awaitingNetworkStart = false;
    stallTimer?.cancel();
    if (retryable &&
        !background &&
        !pausedByUser &&
        (retryAfter != null
            ? stall.requestSourceRetry(retryAfter)
            : (action ?? stall.requestRetry()) == StallAction.reopen)) {
      final revision = openRevision;
      // A bad prefix must not be reused. A failed direct public MP4 can
      // instead use the validated byte-range reader on its next attempt.
      final source = failedSource ?? cencSource;
      final tryRanges =
          !kIsWeb &&
          !failedBuffered &&
          buffered == null &&
          localSource == null &&
          source?.publicVideo == true;
      if (androidVideo &&
          retryAfter == null &&
          (missingVideo || stall.retries >= 2)) {
        _recoveryShortEdge = source?.lowerShortEdge ?? _recoveryShortEdge;
      }
      void reopen() {
        if (closed || background || pausedByUser || revision != openRevision) {
          return;
        }
        unawaited(
          _open(
            index,
            file: episode,
            resumeMs: retryPosition,
            recovering: true,
            retryPublic: tryRanges ? source : null,
          ),
        );
      }

      retryTimer = Timer(retryAfter ?? stall.retryDelay, reopen);
    } else {
      showControls = true;
      if (mediaOpened && player.state.playing) unawaited(player.pause());
    }
    _cadence();
    _update();
  }

  void _watchPlayback() {
    bool active() =>
        !closed &&
        !opening &&
        !failed &&
        !completed &&
        !pausedByUser &&
        mediaOpened &&
        (!kIsWeb ||
            player.state.playing ||
            player.state.buffering ||
            awaitingNetworkStart);
    if (!active()) {
      stallTimer?.cancel();
      stall.suspend();
      return;
    }
    if (stallTimer?.isActive == true) return;
    final revision = openRevision;
    var idleSamples = 0;
    var checkingIdle = false;
    var lastPosition = player.state.position;
    Future<void> checkIdle(Duration position) async {
      if (checkingIdle) return;
      checkingIdle = true;
      final idle = await playerIsIdle(player);
      checkingIdle = false;
      if (closed ||
          revision != openRevision ||
          !active() ||
          background ||
          seeking ||
          dragging != null ||
          player.state.position != position) {
        return;
      }
      idleSamples = idle ? idleSamples + 1 : 0;
      if (idleSamples >= 2) _recover();
    }

    void check() {
      if (!active() ||
          background ||
          seeking ||
          dragging != null ||
          failed ||
          completed) {
        stall.suspend();
        idleSamples = 0;
        return;
      }
      final position = player.state.position;
      if (position != lastPosition) {
        lastPosition = position;
        idleSamples = 0;
      } else if (!kIsWeb && elapsed.elapsed >= const Duration(seconds: 1)) {
        unawaited(checkIdle(position));
      }
      // Audio may keep the clock moving after a codec rejects the video.
      if (_missingAndroidVideo &&
          !player.state.buffering &&
          player.state.position > Duration.zero &&
          elapsed.elapsed >= const Duration(seconds: 3)) {
        _recover(missingVideo: true);
        return;
      }
      final action = stall.observe(
        elapsed.elapsed,
        player.state.position,
        player.state.buffer,
        waitingForData: awaitingNetworkStart || player.state.buffering,
      );
      if (action != StallAction.wait) {
        _recover(action: action);
      }
    }

    stallTimer = Timer.periodic(const Duration(seconds: 1), (_) => check());
    check();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    routeCurrent = ModalRoute.isCurrentOf(context) ?? true;
    if (waitingForLandscape) {
      final pane = playbackPane(MediaQuery.of(context));
      if (pane.width >= pane.height) {
        waitingForLandscape = false;
        orientationTimeout?.cancel();
      }
    }
    _scheduleControls();
    if (routeCurrent && advancePending) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_advance()),
      );
    }
  }

  bool get _canHideControls =>
      !closed &&
      showControls &&
      routeCurrent &&
      !background &&
      !opening &&
      !(_recommendationIntro && awaitingNetworkStart) &&
      !completed &&
      !failed &&
      !seeking &&
      dragging == null &&
      !pausedByUser;

  void _scheduleControls({bool interacted = false}) {
    if (!_canHideControls || interacted) hideControls?.cancel();
    if (!_canHideControls || hideControls?.isActive == true) {
      return;
    }
    hideControls = Timer(const Duration(seconds: 3), () {
      if (!_canHideControls || ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      setState(() => showControls = false);
    });
  }

  void _reveal() {
    if (closed) return;
    if (!showControls) {
      if (!seeking && dragging == null) timeline.value = previous;
      setState(() => showControls = true);
    }
    _scheduleControls(interacted: true);
  }

  void _dismissControls() {
    if (closed || !showControls) return;
    hideControls?.cancel();
    setState(() => showControls = false);
  }

  void _toggleControls() {
    if (showControls) {
      _dismissControls();
    } else {
      _reveal();
    }
  }

  void _togglePlaying() {
    if (opening || choosingNext || closed || background) return;
    if (retryPending) {
      _pauseRecovery();
      unawaited(player.pause());
      _reveal();
      _update();
    } else if (completed || failed) {
      _reveal();
      unawaited(_open(index, file: episode, resumeMs: retryPosition));
    } else {
      pausedByUser = player.state.playing;
      if (pausedByUser) awaitingNetworkStart = false;
      _reveal();
      unawaited(player.playOrPause());
    }
  }

  void _pauseRecovery() {
    if (!retryPending) return;
    retryTimer!.cancel();
    _recoveryPaused = true;
    pausedByUser = true;
  }

  PlaybackHandoff? get _currentHandoff {
    if (!mediaOpened || opening || failed || seeking || pendingStart != null) {
      return null;
    }
    final duration = player.state.duration.inMilliseconds;
    if (!_matchesDuration(duration)) return null;
    final position = player.state.position.inMilliseconds.clamp(
      0,
      duration - 1,
    );
    return PlaybackHandoff.create(drama.id, episode.id, position, duration);
  }

  Future<void> _openHandoff(bool rotated) async {
    if (_sharing) return;
    final checkpoint = _currentHandoff;
    final receive = widget.onReceiveHandoff;
    if (checkpoint == null && receive == null) return;
    _sharing = true;
    hideControls?.cancel();
    try {
      final incoming = checkpoint == null
          ? await showHandoffReceiver(context, rotated: rotated)
          : await showHandoffShare(
              context,
              handoff: checkpoint,
              title: drama.title,
              episode: episodeDisplayTitle(context, episode.title),
              rotated: rotated,
              canReceive: receive != null,
            );
      if (mounted && incoming != null) {
        await receive?.call(incoming);
      }
    } finally {
      _sharing = false;
      if (mounted) _reveal();
    }
  }

  Future<void> _enableSound() async {
    await player.setVolume(100);
    _mutedAutoplay = false;
    _update();
  }

  Future<void> _toggleLandscape() async {
    final revision = ++orientationRevision;
    final forceLandscape = !landscape;
    final requestNative = forceLandscape && playbackOnPhone(context);
    final pane = playbackPane(MediaQuery.of(context));
    orientationTimeout?.cancel();
    setState(() {
      landscape = forceLandscape;
      waitingForLandscape = requestNative && pane.height > pane.width;
    });
    _reveal();
    if (!requestNative) {
      if (requestedNativeLandscape) {
        requestedNativeLandscape = false;
        await setPlaybackOrientation(landscape: false);
      }
      return;
    }
    requestedNativeLandscape = true;
    final accepted = await setPlaybackOrientation(landscape: true);
    if (closed || revision != orientationRevision || !waitingForLandscape) {
      return;
    }
    if (!accepted) {
      setState(() => waitingForLandscape = false);
      return;
    }
    orientationTimeout = Timer(const Duration(milliseconds: 450), () {
      if (!closed) setState(() => waitingForLandscape = false);
    });
  }

  bool get isFullscreen => browserFullscreen ?? fullscreen;

  Future<void> _toggleFullscreen() async {
    if (closed || smallWindow || changingFullscreen) return;
    final enabled = !isFullscreen;
    changingFullscreen = true;
    try {
      await setTheaterFullscreen(enabled);
      fullscreen = enabled;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                '无法切换全屏',
                '無法切換全螢幕',
                'Could not switch fullscreen mode',
              ),
            ),
          ),
        );
      }
    } finally {
      changingFullscreen = false;
    }
    if (mounted && !closed) {
      _reveal();
      _update();
    }
  }

  Future<void> _enterSmallWindow() async {
    if (!widget.allowSmallWindow || opening || seeking || closed) return;
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    final allowed = androidVideo ? await smallWindowAllowed() : null;
    if (!mounted || closed || opening || seeking) return;
    final entered =
        allowed != false &&
        await enterSmallWindow(width > 0 && height > 0 ? width / height : 1.0);
    if (mounted && !entered) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            allowed == false
                ? context.tr(
                    '请在系统设置中允许画中画',
                    '請在系統設定中允許子母畫面',
                    'Allow picture-in-picture in system settings',
                  )
                : context.tr(
                    '暂时无法进入小窗',
                    '暫時無法進入小窗',
                    'Could not enter picture-in-picture',
                  ),
          ),
        ),
      );
    }
  }

  Future<void> _showDanmaku(bool rotated) async {
    final current = (drama.id, episode.id);
    final choice = await showPlayerDialog<DanmakuSettings>(
      context: context,
      rotated: rotated,
      builder: (_) => DanmakuSettingsDialog(initial: danmaku),
    );
    if (choice != null &&
        mounted &&
        !closed &&
        current == (drama.id, episode.id)) {
      setState(() => danmaku = choice);
    }
  }

  bool _canPrefetch() {
    if (closed ||
        _prefetchSuspended ||
        !mediaOpened ||
        opening ||
        background ||
        !routeCurrent ||
        pausedByUser ||
        completed ||
        failed ||
        seeking ||
        dragging != null ||
        switchingQuality ||
        widget.preferOffline ||
        (cencSource?.preview == true && !_usingHongguoPublicVideo) ||
        !(episode.isFullLength ||
            episode.needsHongguoAppStream ||
            _usingHongguoPublicVideo)) {
      return false;
    }
    return _hasPlaybackReserve(_recentlyRebuffered ? 9 : 5);
  }

  bool get _recentlyRebuffered =>
      _lastRebuffer != null &&
      elapsed.elapsed - _lastRebuffer! < const Duration(seconds: 15);

  bool _hasPlaybackReserve(int seconds) {
    final state = player.state;
    if (!state.playing || state.buffering) return false;
    final ahead = state.buffer - state.position;
    return state.duration > Duration.zero &&
        (state.buffer >= state.duration - const Duration(milliseconds: 500) &&
                state.buffer > Duration.zero ||
            ahead.inMilliseconds >= seconds * 1000 * state.rate);
  }

  Episode _preferredFile(Episode file, int edge) {
    if (widget.preferOffline ||
        file.encodings == null ||
        hasPlaybackDownload(file)) {
      return file;
    }
    return preferredEncoding(file, edge);
  }

  Future<PlaybackSource?> _prepareSource(
    Episode episode,
    String? local,
    bool Function() current,
  ) async {
    if (local == null && episode.hasHongguoPublicVideo) {
      // Open the publisher's public MP4 immediately. Only a decoder can tell
      // which cut is currently served at the address.
      return PlaybackSource(episode.url, preview: true, publicVideo: true);
    }
    return widget.openCenc(
      episode,
      local,
      PlaybackRequest(
        current,
        shortEdge: _recoveryShortEdge ?? preferredShortEdge,
        allowPreview: true,
        publication: drama.publicationOf(episode, hint: index),
        onEpisodePage: (page) {
          if (current()) _episodePage = page;
        },
      ),
    );
  }

  Future<void> _open(
    int next, {
    Drama? series,
    Episode? file,
    int? resumeMs,
    PlaybackSource? replacement,
    bool play = true,
    bool recovering = false,
    PlaybackSource? retryPublic,
    bool automatic = false,
    bool recommendation = false,
    bool swipe = false,
    bool deferInitialSeek = false,
  }) async {
    if (closed) return;
    final revision = ++openRevision;
    final keepDeparting =
        mediaOpened &&
        !opening &&
        !failed &&
        !recovering &&
        !switchingQuality &&
        !_prefetchSuspended &&
        replacement == null;
    if (switchingQuality || replacement != null) prefetch.cancel();
    switchingQuality = false;
    final outputFailed = recovering && mediaOpened;
    double? replacedPlayerRate;
    retryTimer?.cancel();
    retryPosition = null;
    hideControls?.cancel();
    if (automatic) showControls = false;
    pausedByUser = !play;
    stallTimer?.cancel();
    if (!recovering) {
      stall = PlaybackStall();
      _recoveryShortEdge = null;
      _episodePage = null;
    }
    stall.suspend();
    bool current() => !closed && revision == openRevision;
    if (!opening && !completed) _save();
    final existing = (drama.id, episode.id);
    if (series != null) _recommendationIntro = recommendation;
    opening = true;
    _openingVideo = false;
    mediaOpened = false;
    awaitingNetworkStart = false;
    _issue = null;
    _recoveryPaused = false;
    completed = false;
    advancePending = false;
    dragging = null;
    _queuedJump = null;
    _jumpTimer?.cancel();
    _jumpDirection = null;
    if (series != null) {
      drama = series;
      playedInSession.remove(drama.id);
      playedInSession.add(drama.id);
    }
    index = next;
    episode = file ?? _preferredFile(drama.episodes[index], preferredShortEdge);
    final changedEpisode = existing != (drama.id, episode.id);
    _canSkipOpening = revision == 1 || changedEpisode || recovering || failed;
    failed = false;
    // MediaCodec may clear the surface as soon as the old track stops.
    // Reuse the cover during a switch, keeping the delay for the spinner.
    _showOpeningPoster = revision == 1 || changedEpisode;
    _premiere = _recommendationIntro
        ? widget.recommendations?.after(drama)
        : null;
    final nextPremiere = _premiere;
    _premiereAfter = nextPremiere != null
        ? widget.recommendations?.after(nextPremiere.season)
        : null;
    _thirdPremiere = _premiereAfter == null
        ? null
        : widget.recommendations?.after(_premiereAfter!.season);
    _priorPremiere = _recommendationIntro
        ? widget.recommendations?.before(drama)
        : null;
    final following = drama.nextEpisodeIndex(index);
    _following = following == null ? null : (season: drama, index: following);
    _previousInWindow = _priorPremiere ?? _adjacentEpisode(-1);
    _upcoming = _upcomingEpisodes();
    if (changedEpisode) {
      _prefetchSuspended = false;
      danmaku = danmaku.withCues(const []);
    }
    pendingStart = null;
    _restorePublicPosition = null;
    previous = resumeMs ?? 0;
    timeline.value = previous;
    _cadence();
    _update();
    RetainableMedia? departing;
    try {
      final old = localSource;
      final oldCenc = cencSource;
      final oldBuffer = buffered;
      if (keepDeparting &&
          changedEpisode &&
          !_prefetchSuspended &&
          oldBuffer is RetainableMedia &&
          oldBuffer.canRetain) {
        departing = oldBuffer;
      }
      buffered = null;
      cencSource = replacement;
      localSource = null;
      try {
        await Future.wait([
          if (oldBuffer != null && departing == null)
            oldBuffer.close()
          else if (oldBuffer == null && oldCenc != null)
            closeCencPlayback(url: oldCenc.url),
          if (player.state.playlist.medias.isNotEmpty) player.stop(),
        ]);
      } finally {
        releaseOfflinePath(old);
      }
      if (!current()) return;
      if (directOutput &&
          !_androidEmulator &&
          (outputFailed || !episode.needsHongguoAppStream)) {
        final oldPlayer = player;
        replacedPlayerRate = oldPlayer.state.rate;
        for (final subscription in subscriptions) {
          unawaited(subscription.cancel());
        }
        subscriptions.clear();
        directOutput = false;
        _createPlayer();
        _update();
        await disposeVideoPlayer(oldPlayer, directOutput: true);
        if (!current()) return;
      }
      final availableDeparture = !background && !_prefetchSuspended
          ? departing
          : null;
      if (availableDeparture != null) departing = null;
      final prepared = await prefetch.select(
        (season: drama, index: index),
        playedInSession,
        preferredShortEdge,
        previous: _previousInWindow,
        next: _premiere ?? _adjacentEpisode(1),
        departing: availableDeparture,
        recommendations: _recommendationIntro,
        waitForSource: swipe
            ? const Duration(milliseconds: 180)
            : const Duration(seconds: 2),
      );
      if (!current()) {
        await prepared?.close();
        return;
      }
      buffered = prepared;
      final local =
          replacement == null &&
              (widget.preferOffline ||
                  !episode.needsHongguoAppStream &&
                      hasPlaybackDownload(episode))
          ? await offlinePath(episode)
          : null;
      if (!current()) {
        releaseOfflinePath(local);
        return;
      }
      localSource = local;
      if (local != null && prepared != null) {
        buffered = null;
        await prepared.close();
        if (!current()) return;
      }
      if (retryPublic != null &&
          current() &&
          local == null &&
          buffered == null) {
        try {
          final range = await prepareAhead(
            episode,
            PlaybackRequest(current),
            (_, _, _) async => retryPublic,
          );
          if (!current()) {
            await range?.close();
            return;
          }
          buffered = range;
        } catch (error) {
          if (!current()) return;
          if (isPlaybackRequestDenied(error)) rethrow;
        }
      }
      final stored = widget.library.latest(drama.id, episode.id);
      void restorePosition({bool preview = false}) {
        final shortSource = local != null || preview;
        final prior =
            stored != null &&
                !episode.replacesShorterCut(stored, localFile: shortSource) &&
                !episode.hasLongerHistory(stored, localFile: shortSource)
            ? stored
            : null;
        previous =
            resumeMs ??
            (prior == null || prior.completed ? 0 : prior.positionMs);
        if (preview && previous >= episode.durationMs!) previous = 0;
        watched = prior?.watchedMs ?? 0;
        watchedSinceSave = false;
        timeline.value = previous;
      }

      restorePosition();
      final cenc = buffered != null
          ? buffered!.source
          : replacement ??
                (local == null ? retryPublic : null) ??
                await _prepareSource(episode, local, current);
      if (!current()) {
        if (cenc != null && replacement == null) {
          await closeCencPlayback(url: cenc.url);
        }
        return;
      }
      cencSource = cenc;
      if (_usingHongguoPublicVideo) {
        _restorePublicPosition = (duration) {
          final prior =
              stored != null && (stored.durationMs - duration).abs() <= 1000
              ? stored
              : null;
          final position =
              resumeMs ??
              (prior == null || prior.completed ? 0 : prior.positionMs);
          previous = position >= 0 && position < duration ? position : 0;
          watched = prior?.watchedMs ?? 0;
          watchedSinceSave = false;
          pendingStart = previous > 0 ? previous : null;
          timeline.value = previous;
        };
      } else if (cenc?.preview == true) {
        restorePosition(preview: true);
      }
      if (!kIsWeb &&
          !recovering &&
          cenc == null &&
          local == null &&
          buffered == null) {
        final stream = await openPublisherStream(episode, current);
        if (!current()) {
          await stream?.close();
          return;
        }
        buffered = stream;
      }
      final surfaceReady =
          directOutput &&
          await prepareAndroidSurface(player, cenc, local, current);
      if (!current()) return;
      final deferSeek =
          deferInitialSeek ||
          _usingHongguoPublicVideo ||
          kIsWeb ||
          (_androidEmulator && play && !surfaceReady);
      pendingStart = deferSeek && !_usingHongguoPublicVideo && previous > 0
          ? previous
          : null;
      final source =
          cenc?.url ?? local ?? buffered?.url ?? await playbackUrl(episode);
      if (!current()) return;
      if (source.trim().isEmpty) throw const PlaybackSourceUnavailable();
      final http =
          source.startsWith('https://') || source.startsWith('http://');
      awaitingNetworkStart = http && play && !background;
      _openingVideo = true;
      _update();
      if (kIsWeb) _browserVideo.prepare(prefetched: buffered != null);
      var openExpired = false;
      await openPlayerMedia(
        player,
        Media(
          source,
          httpHeaders: http ? const {'Cache-Control': 'no-store'} : null,
          start: !deferSeek && previous > 0
              ? Duration(milliseconds: previous)
              : null,
        ),
        play: play && !background,
        active: () => !openExpired && current(),
        bufferBytes: playbackBufferBytes(
          cenc?.bytes,
          cenc?.publishedMs,
          recovering: recovering,
        ),
        onAutoplayMuted: () {
          _mutedAutoplay = true;
          _update();
        },
      ).timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          openExpired = true;
          throw TimeoutException('Decoder open timed out');
        },
      );
      if (!current()) return;

      final rate = widget.preferences?.playbackRate ?? replacedPlayerRate;
      if (rate != null && rate != player.state.rate) await player.setRate(rate);
      if (!current()) return;
      mediaOpened = true;
      if (!closed && background) await player.pause();
    } catch (error) {
      if (!current()) return;
      awaitingNetworkStart = false;
      final cenc = cencSource;
      final cached = buffered;
      buffered = null;
      final local = localSource;
      cencSource = null;
      localSource = null;
      try {
        await Future.wait([
          if (cached != null)
            cached.close()
          else if (cenc != null)
            closeCencPlayback(url: cenc.url),
          player.stop(),
        ]);
      } catch (_) {
        // A failing decoder must still release the acquired offline file.
      } finally {
        releaseOfflinePath(local);
      }
      if (!current()) return;
      final limited = isHongguoIdentityLimited(error);
      final backoff = hongguoBackoff(error);
      final delay = backoff?.delay;
      _issue = switch (error) {
        StreamingWorkerUnavailable() => PlaybackIssue.worker,
        _ when isPlaybackSourceUnavailable(error) => PlaybackIssue.unavailable,
        _ when isPlaybackRequestDenied(error) => PlaybackIssue.denied,
        _ when limited => switch (backoff?.cause) {
          HongguoBackoff.empty => PlaybackIssue.empty,
          HongguoBackoff.rateLimited => PlaybackIssue.limited,
          _ => PlaybackIssue.busy,
        },
        _ => null,
      };
      if (limited) prefetch.deferHongguo(delay);
      _recover(
        retryAfter: delay,
        failedSource: cenc,
        failedBuffered: cached != null,
        retryable:
            (_issue == null || delay != null) &&
            error is! FormatException &&
            error is! UnsupportedError,
      );
    } finally {
      departing?.close().ignore();
    }
    if (!current()) return;
    opening = false;
    _resumeWhenReady();
    _scheduleControls();
    lastWrite = 0;
    lastTick = 0;
    elapsed.reset();
    elapsed.start();
    _lastRebuffer = null;
    _watchPlayback();
    _resetEvidence();
    _cadence();
    _update();
  }

  EpisodeChoice? _adjacentEpisode(int offset) {
    if (offset > 0) {
      if (_following != null) return _following;
    } else {
      final previous = drama.previousEpisodeIndex(index);
      if (previous != null) return (season: drama, index: previous);
    }
    final atBoundary = offset > 0
        ? drama.endsSeasonAt(index)
        : drama.startsSeasonAt(index);
    if (!atBoundary) return null;
    final season = widget.library.neighboringSeason(drama, offset);
    if (season == null) return null;
    final first = drama.adjacentSeasonEpisode(season, offset);
    return first == null ? null : (season: season, index: first);
  }

  List<EpisodeChoice> _upcomingEpisodes() {
    final choices = <EpisodeChoice>[];
    var next = _adjacentEpisode(1);
    while (next != null && choices.length < 3 && _canWarmAhead(next)) {
      choices.add(next);
      final season = next.season;
      final nextIndex = season.nextEpisodeIndex(next.index);
      if (nextIndex != null) {
        next = (season: season, index: nextIndex);
      } else if (season.endsSeasonAt(next.index)) {
        final following = widget.library.neighboringSeason(season, 1);
        final first = following == null
            ? null
            : season.adjacentSeasonEpisode(following, 1);
        next = first == null ? null : (season: following!, index: first);
      } else {
        break;
      }
    }
    return choices;
  }

  bool get _canNavigate =>
      !choosingNext &&
      !choosingEpisode &&
      !seeking &&
      dragging == null &&
      !closed &&
      !background &&
      !smallWindow;

  bool get _canChangeEpisode => !opening && _canNavigate;

  // Swipes can supersede the initial lookup, navigation or a retry. Picker
  // and quality changes still require the selected file to finish opening.
  bool get _canStepEpisode => (!opening || _canSkipOpening) && _canNavigate;

  Future<void> _advance() async {
    if (closed ||
        !advancePending ||
        !completed ||
        failed ||
        opening ||
        choosingNext ||
        choosingEpisode ||
        seeking ||
        dragging != null ||
        background ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    advancePending = false;
    if (!episode.isFullLength &&
        !_playingPublishedCut &&
        (!episode.playsHongguoApp || localSource != null || _showingPreview)) {
      _reveal();
      return;
    }
    final next = prefetch.next ?? _adjacentEpisode(1);
    if (next != null) {
      await _open(next.index, series: next.season, automatic: true);
      return;
    }
    if (!drama.endsSeasonAt(index)) {
      _reveal();
      return;
    }
    choosingNext = true;
    _update();
    final revision = openRevision;
    bool active() =>
        !closed &&
        completed &&
        revision == openRevision &&
        !background &&
        routeCurrent;
    EpisodeChoice? choice;
    try {
      choice = await widget.library.followingEpisode(
        (season: drama, index: index),
        playedInSession,
        active,
      );
      if (!active()) {
        if (!closed && completed && revision == openRevision) {
          advancePending = true;
        }
        return;
      }
    } catch (error) {
      if (kDebugMode) {
        debugPrint('Playlist selection failed: ${error.runtimeType}');
      }
    } finally {
      choosingNext = false;
      _update();
    }
    if (choice != null) {
      await _open(choice.index, series: choice.season, automatic: true);
    } else {
      _reveal();
    }
  }

  bool get _canSkipRecommendation => _recommendationIntro && _canNavigate;

  EpisodeChoice? get _nextRecommendation =>
      _canSkipRecommendation ? _premiere : null;

  EpisodeChoice? _recommendationFor(int offset) => !_canSkipRecommendation
      ? null
      : offset > 0
      ? _premiere
      : _priorPremiere;

  SwipePreview? _stepPreview(int offset) {
    final premiere = _recommendationFor(offset);
    final target =
        premiere ?? (_canStepEpisode ? _adjacentEpisode(offset) : null);
    if (target == null) return null;
    final file = target.season.episodes[target.index];
    final episodeTitle = episodeDisplayTitle(context, file.title);
    return (
      series: target.season.id,
      episode: file.id,
      label: premiere != null
          ? target.season.title
          : target.season.id == drama.id
          ? episodeTitle
          : '${target.season.title} · $episodeTitle',
    );
  }

  bool _stepEpisode(int offset) {
    if (_recommendationFor(offset) case final target?) {
      // A gesture during source lookup or a stall is not viewing feedback.
      if (offset > 0 &&
          mediaOpened &&
          !opening &&
          !failed &&
          !completed &&
          !pausedByUser &&
          !player.state.buffering &&
          (player.state.width ?? 0) > 0 &&
          watched >= 300 &&
          watched <= 4500 &&
          previous <= 6000) {
        unawaited(widget.library.recordRecommendationSkip(drama));
      }
      selectionFeedback();
      unawaited(
        _open(
          target.index,
          series: target.season,
          resumeMs: 0,
          recommendation: true,
          swipe: true,
        ),
      );
      return true;
    }
    return _stepWithinSeries(offset);
  }

  // Keyboard navigation always follows episode order, even during the
  // recommendation intro when vertical swipes still browse other titles.
  bool _stepWithinSeries(int offset) {
    if (!_canStepEpisode) return false;
    if (_adjacentEpisode(offset) case final target?) {
      selectionFeedback();
      unawaited(_open(target.index, series: target.season, swipe: true));
      return true;
    }
    if (offset > 0 && completed && !failed) {
      advancePending = true;
      unawaited(_advance());
      return false;
    }
    _reveal();
    return false;
  }

  void _seekBy(int offsetMs) {
    if (opening ||
        choosingNext ||
        closed ||
        background ||
        (completed && offsetMs > 0) ||
        failed ||
        dragging != null ||
        player.state.duration <= Duration.zero) {
      return;
    }
    final from =
        _queuedJump ??
        (seeking || _jumpDirection != null
            ? timeline.value
            : player.state.position.inMilliseconds);
    final target = (from + offsetMs).clamp(
      0,
      player.state.duration.inMilliseconds,
    );
    if (target == from) return;
    _jumpDirection = offsetMs.sign;
    _jumpTimer?.cancel();
    _jumpTimer = Timer(const Duration(milliseconds: 650), () {
      _jumpDirection = null;
      _update();
    });
    _reveal();
    if (seeking) {
      // Collapse rapid key repeats into one pending decoder seek.
      _queuedJump = target;
      _update();
    } else {
      unawaited(_seek(target));
    }
  }

  int lastTick = 0;
  bool hasBaseline = false;

  void _resetEvidence() {
    hasBaseline = false;
    lastTick = elapsed.elapsedMilliseconds;
  }

  Future<void> _seek(int target) async {
    if (closed || seeking || opening) return;
    seeking = true;
    stall.suspend();
    final revision = openRevision;
    target = target.clamp(0, player.state.duration.inMilliseconds);
    timeline.value = target;
    _resetEvidence();
    _update();
    try {
      await player.seek(Duration(milliseconds: target));
      if (!closed && revision == openRevision) {
        if (target < player.state.duration.inMilliseconds) {
          completed = false;
          advancePending = false;
        }
        previous = target;
        _save(userSeek: true);
      }
    } catch (_) {
      if (!closed && revision == openRevision) {
        _queuedJump = null;
        timeline.value = previous;
        _recover();
      }
    } finally {
      if (!closed) {
        seeking = false;
        final queued = _queuedJump;
        _queuedJump = null;
        _resetEvidence();
        _scheduleControls();
        _cadence();
        _update();
        if (queued != null &&
            revision == openRevision &&
            !background &&
            !failed &&
            queued != target) {
          unawaited(_seek(queued));
        } else if (advancePending) {
          unawaited(_advance());
        }
      }
    }
  }

  bool _resumeWhenReady() {
    if (closed || opening || seeking || failed) return false;
    final duration = player.state.duration.inMilliseconds;
    if (_restorePublicPosition case final restore?) {
      if (!_matchesDuration(duration)) return true;
      _restorePublicPosition = null;
      restore(duration);
    }
    final resume = pendingStart;
    if (resume == null) return false;
    if (!_matchesDuration(duration)) return true;
    // Native HLS can report its manifest duration before the demuxer accepts
    // a seek. Wait for playback to advance so the shared position is applied.
    if (!kIsWeb &&
        !pausedByUser &&
        isPublisherEpisode(episode) &&
        (player.state.buffering || player.state.position <= Duration.zero)) {
      return true;
    }
    if (_androidEmulator &&
        player.state.playing &&
        player.state.position <= Duration.zero) {
      return true;
    }
    pendingStart = null;
    unawaited(_seek(resume < duration ? resume : 0));
    return true;
  }

  bool _matchesDuration(int duration) =>
      duration > 0 &&
      (_usingHongguoPublicVideo ||
          !(episode.isFullLength || cencSource?.preview == true) ||
          episode.matchesRecordedDuration(duration));

  void _position(Duration position) {
    if (closed || opening || seeking || background || !mediaOpened) return;
    final ms = position.inMilliseconds, now = elapsed.elapsedMilliseconds;
    if (ms > 0 && awaitingNetworkStart) {
      awaitingNetworkStart = false;
      _scheduleControls();
      _update();
    }
    if (_recommendationIntro &&
        ms >= StartupRecommendations.introLimit.inMilliseconds &&
        !_showingPreview &&
        (episode.isFullLength ||
            episode.playsHongguoApp ||
            _playingPublishedCut)) {
      _recommendationIntro = false;
      _previousInWindow = _adjacentEpisode(-1);
      prefetch.finishRecommendationIntro();
      _update();
    }
    final duration = player.state.duration.inMilliseconds;
    if (duration > 0 && !_matchesDuration(duration)) {
      _recover(retryable: false);
      return;
    }
    if (failed) {
      // A final timeupdate can precede the pause event after a read error.
      if (!retryPending ||
          kIsWeb && _browserVideo.hasError ||
          _missingAndroidVideo ||
          !player.state.playing ||
          player.state.buffering ||
          ms <= previous) {
        return;
      }
      failed = false;
      retryTimer?.cancel();
      retryPosition = null;
      _watchPlayback();
      _resetEvidence();
      _scheduleControls();
      _update();
    }
    if (_resumeWhenReady()) return;
    final delta = ms - previous;
    final advancing = player.state.playing && !player.state.buffering;
    if (hasBaseline &&
        advancing &&
        delta > 0 &&
        delta <= (now - lastTick) * player.state.rate + 750) {
      final credited = math.min(
        (delta / player.state.rate).round(),
        math.max(0, now - lastTick),
      );
      watched += credited;
      if (credited > 0) watchedSinceSave = true;
    }
    hasBaseline = advancing;
    previous = ms;
    lastTick = now;
    final comments = danmaku.enabled && danmaku.cues.isNotEmpty;
    if ((showControls || comments) &&
        !smallWindow &&
        dragging == null &&
        (timeline.value - ms).abs() >= (comments ? 125 : 250)) {
      timeline.value = ms;
    }
    if (advancing && !_prefetchSuspended) _updatePrefetch(ms, duration, now);
    if (now - lastWrite >= 10000) {
      _save();
      lastWrite = now;
    }
  }

  bool _canWarmAhead(EpisodeChoice choice) {
    final file = choice.season.episodes[choice.index];
    if (!kIsWeb && (file.hasHongguoPublicVideo || file.needsHongguoAppStream)) {
      return true;
    }
    return file.isFullLength &&
        file.url.isNotEmpty &&
        !file.url.startsWith('asset:') &&
        (!kIsWeb || file.clearKeyUrl == null);
  }

  void _updatePrefetch(int ms, int duration, int now) {
    final premiere = _nextRecommendation;
    final stageEpisodes =
        premiere == null && (!_usingHongguoPublicVideo || _playingPublishedCut);
    final reachedWarmup = math.min(ms, now) >= (premiere == null ? 1000 : 700);
    if (!reachedWarmup &&
        !(stageEpisodes && PlaybackPrefetch.stage(ms, duration) > 0)) {
      return;
    }
    final deep = _hasPlaybackReserve(_recentlyRebuffered ? 12 : 8);
    final backward = _previousInWindow;
    prefetch.keepPrevious(backward);
    final early = premiere == null && reachedWarmup
        ? _upcoming
        : const <EpisodeChoice>[];
    final second = _premiereAfter;
    final third = _thirdPremiere;
    prefetch.update(
      ms,
      duration,
      swipe: premiere != null && _canWarmAhead(premiere) ? premiere : null,
      followingSwipe:
          premiere != null && second != null && _canWarmAhead(second)
          ? second
          : null,
      thirdSwipe: premiere != null && third != null && _canWarmAhead(third)
          ? third
          : null,
      allowFollowingSwipe: deep,
      stageEpisodes: stageEpisodes,
      earlyEpisodes: early,
      warmPrevious:
          reachedWarmup && backward != null && _canWarmAhead(backward),
    );
  }

  void _save({bool userSeek = false}) {
    final duration = player.state.duration.inMilliseconds;
    if (opening ||
        !mediaOpened ||
        !_matchesDuration(duration) ||
        // Short clips can reach EOF before two advancing position events.
        // Save the verified completion without inventing watch time.
        (watched <= 0 && !userSeek && !completed)) {
      return;
    }
    final prior = widget.library.latest(drama.id, episode.id);
    if (prior != null) {
      final preserve = _usingHongguoPublicVideo
          ? _showingPreview && prior.durationMs > duration + 1000
          : episode.hasLongerHistory(
              prior,
              localFile: localSource != null || _showingPreview,
            );
      if (preserve) return;
    }
    final position = (completed ? duration : previous).clamp(0, duration);
    if (!watchedSinceSave &&
        prior != null &&
        prior.positionMs == position &&
        prior.durationMs == duration &&
        prior.completed == completed) {
      return;
    }
    // A seek saves the resume point without making old viewing evidence recent.
    final updated = watchedSinceSave || prior == null
        ? DateTime.now().millisecondsSinceEpoch ~/ 1000
        : prior.updated;
    watchedSinceSave = false;
    widget.library.record(
      Progress(
        drama: drama.id,
        episode: episode.id,
        positionMs: position,
        durationMs: duration,
        watchedMs: watched.clamp(0, duration),
        updated: updated,
        completed: completed,
      ),
    );
  }

  void _cadence() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final selected = player.state.track.video;
    final tracks = player.state.tracks.video.where((t) => (t.fps ?? 0) > 0);
    final fps = selected.id == 'no'
        ? 0.0
        : (selected.fps ?? 0) > 0
        ? selected.fps!
        : tracks.where((t) => t.id == selected.id).firstOrNull?.fps ??
              tracks.firstOrNull?.fps ??
              0.0;
    final next =
        closed ||
            opening ||
            failed ||
            completed ||
            background ||
            !player.state.playing
        ? 0.0
        : fps * player.state.rate;
    if (next == requested) return;
    requested = next;
    unawaited(displayChannel.invokeMethod<void>('cadence', next));
  }

  @override
  void didHaveMemoryPressure() {
    // Keep the decoder and its current source alive. Wait until a new episode
    // before spending memory on another speculative session.
    _prefetchSuspended = true;
    prefetch.cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final revision = ++visibilityChange;
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive) {
      final wasBackground = background;
      background = false;
      _cadence();
      if (wasBackground) {
        if (advancePending) {
          unawaited(_advance());
        } else if (!opening && !player.state.playing) {
          pausedByUser = true;
          _reveal();
        }
        _scheduleControls();
        _update();
      }
      return;
    }
    unawaited(_checkVisibility(state, revision));
  }

  void _refreshVisibility() {
    if (!closed) {
      didChangeAppLifecycleState(
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
      );
    }
  }

  Future<void> _checkVisibility(AppLifecycleState state, int revision) async {
    final visible =
        state != AppLifecycleState.detached && await videoInSmallWindow();
    if (closed || visibilityChange != revision) return;
    background = !visible;
    if (background) _pauseRecovery();
    _scheduleControls();
    _resetEvidence();
    _cadence();
    _update();
    if (background) {
      prefetch.cancel();
      awaitingNetworkStart = false;
      await player.pause();
      if (!closed) _save();
    }
  }

  @override
  void dispose() {
    closed = true;
    _jumpTimer?.cancel();
    prefetch.cancel();
    retryTimer?.cancel();
    removePipListener();
    removeFullscreenListener();
    hideControls?.cancel();
    orientationTimeout?.cancel();
    if (requestedNativeLandscape) {
      unawaited(setPlaybackOrientation(landscape: false));
    }
    stallTimer?.cancel();
    if (androidVideo) displayChannel.setMethodCallHandler(null);
    _cadence();
    _save();
    elapsed.stop();
    WidgetsBinding.instance.removeObserver(this);
    for (final s in subscriptions) {
      unawaited(s.cancel());
    }
    timeline.dispose();
    final source = localSource;
    final url = cencSource?.url;
    localSource = null;
    cencSource = null;
    unawaited(_disposePlayback(source, url, buffered));
    buffered = null;
    super.dispose();
  }

  Future<void> _disposePlayback(
    String? file,
    String? url,
    BufferedMedia? cached,
  ) async {
    try {
      await Future.wait([
        disposeVideoPlayer(player, directOutput: directOutput),
        if (cached != null)
          cached.close()
        else if (url != null)
          closeCencPlayback(url: url),
      ]);
    } catch (error) {
      if (kDebugMode) {
        debugPrint('Playback teardown failed: ${error.runtimeType}');
      }
    } finally {
      releaseOfflinePath(file);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final colors = Theme.of(context).colorScheme;
    final pane = smallWindow
        ? Offset.zero & mediaQuery.size
        : playbackPane(mediaQuery);
    final rotate =
        landscape &&
        !waitingForLandscape &&
        !smallWindow &&
        pane.height > pane.width;
    final viewport = rotate ? pane.size.flipped : pane.size;
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    final aspect = width > 0 && height > 0 ? width / height : 9 / 16;
    final frameWidth = smallWindow
        ? viewport.width
        : playbackStageWidth(viewport, aspect);
    final portrait =
        !rotate &&
        pane.height >= pane.width &&
        (pane.width < 600 || aspect < 1);
    final playing = retryPending || player.state.playing && !failed;
    final controls = Row(
      children: [
        IconButton.filled(
          tooltip: playing
              ? context.tr('暂停', '暫停', 'Pause')
              : context.tr('播放', '播放', 'Play'),
          onPressed: opening || choosingNext ? null : _togglePlaying,
          icon: AnimatedSwitcher(
            duration: TheaterMotion.duration(context, Durations.short3),
            switchInCurve: Easing.emphasizedDecelerate,
            switchOutCurve: Easing.emphasizedAccelerate,
            child: Icon(
              playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              key: ValueKey(playing),
            ),
          ),
        ),
        Expanded(
          child: ValueListenableBuilder(
            valueListenable: timeline,
            builder: (context, position, _) {
              final duration = opening
                  ? 0
                  : player.state.duration.inMilliseconds;
              final bufferedMs = player.state.buffer.inMilliseconds;
              // A resume position can arrive before the new duration. Keep
              // the disabled slider at the start until it has a real scale.
              final value = duration > 0
                  ? (dragging ?? position.toDouble()).clamp(
                      0.0,
                      duration.toDouble(),
                    )
                  : 0.0;
              final seekBar = SliderTheme(
                data: SliderTheme.of(context).copyWith(trackHeight: 6),
                child: Slider(
                  value: value,
                  max: math.max(1, duration).toDouble(),
                  secondaryTrackValue: bufferedMs > value && duration > 0
                      ? math.min(bufferedMs, duration).toDouble()
                      : null,
                  secondaryActiveColor: colors.primary.withValues(alpha: .48),
                  semanticFormatterCallback: (v) => playbackClock(v.round()),
                  onChangeStart: (v) {
                    dragging = v;
                    hideControls?.cancel();
                  },
                  onChanged: opening || seeking || failed || duration <= 0
                      ? null
                      : (v) {
                          dragging = v;
                          timeline.value = v.round();
                        },
                  onChangeEnd: (v) {
                    dragging = null;
                    _reveal();
                    unawaited(_seek(v.round()));
                  },
                ),
              );
              final clock = Text(
                duration > 0
                    ? '${playbackClock(value.round())} / ${playbackClock(duration)}'
                    : '${playbackClock(position)} / --:--',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: portrait && !MediaQuery.highContrastOf(context)
                      ? colors.onMedia
                      : null,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              );
              return LayoutBuilder(
                builder: (context, constraints) {
                  final clockWidth =
                      MediaQuery.textScalerOf(context).scale(14) * 9;
                  if (constraints.maxWidth < clockWidth + 132) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        SizedBox(width: double.infinity, child: seekBar),
                        clock,
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: seekBar),
                      clock,
                    ],
                  );
                },
              );
            },
          ),
        ),
      ],
    );
    final seasons = widget.library.seasonsFor(drama);
    final handset = playbackOnPhone(context);
    final letterboxed = portrait && !fill && width > height && height > 0;
    final alignment = letterboxed
        ? portraitWideVideoAlignment
        : Alignment.center;
    final quality = videoQualityLabel(width, height);
    final canSelectQuality =
        quality != null ||
        cencSource?.qualities.isNotEmpty == true ||
        episode.encodings?.isNotEmpty == true;
    final qualityAction = _canSelectQuality
        ? () => _selectQuality(rotate)
        : null;
    final count = drama.episodeCount;
    final episodeLabel = [
      episodeDisplayTitle(context, episode.title),
      if (count != null)
        context.tr('共 $count 集', '共 $count 集', 'Episodes: $count'),
      if (_showingPreview) context.tr('预览', '預覽', 'Preview'),
    ].join(' · ');
    final waiting = retryPending
        ? context.tr('正在重新加载', '正在重新載入', 'Reloading')
        : choosingNext
        ? context.tr('正在准备续播', '正在準備續播', 'Preparing to resume')
        : failed
        ? null
        : opening && !_openingVideo
        ? context.tr('正在查找片源', '正在尋找片源', 'Finding a playback source')
        : opening || awaitingNetworkStart
        ? context.tr('正在打开视频', '正在開啟影片', 'Opening video')
        : player.state.buffering && (playing || seeking)
        ? context.tr('正在缓冲', '正在緩衝', 'Buffering')
        : null;
    ImageProvider? loadingPoster;
    if (!smallWindow &&
        (opening || awaitingNetworkStart || retryPending && !mediaOpened)) {
      if (drama.id == widget.drama.id) loadingPoster = widget.poster;
      if (widget.library.posters[drama.id] case final asset?) {
        loadingPoster ??= ResizeImage(
          AssetImage(asset),
          width: 480,
          height: 720,
          policy: ResizeImagePolicy.fit,
        );
      }
    }
    final theater = PlaybackViewport(
      pane: pane,
      rotated: rotate,
      child: Scaffold(
        backgroundColor: colors.scrim,
        resizeToAvoidBottomInset: false,
        body: MouseRegion(
          onHover: (event) {
            if (!smallWindow && event.delta != Offset.zero) _reveal();
          },
          child: EpisodeSwipe(
            enabled: _canStepEpisode || _canSkipRecommendation,
            preview: _stepPreview,
            onStep: _stepEpisode,
            picture: Stack(
              fit: StackFit.expand,
              children: [
                Center(
                  child: SizedBox(
                    width: frameWidth,
                    height: viewport.height,
                    child: FittedBox(
                      fit: fill && !smallWindow ? BoxFit.cover : BoxFit.contain,
                      alignment: smallWindow ? Alignment.center : alignment,
                      clipBehavior: Clip.hardEdge,
                      child: SizedBox(
                        width: width > 0 && height > 0 ? width.toDouble() : 360,
                        height: width > 0 && height > 0
                            ? height.toDouble()
                            : 640,
                        child: videoSurface,
                      ),
                    ),
                  ),
                ),
                if (!smallWindow)
                  Center(
                    child: SizedBox(
                      width: frameWidth,
                      height: viewport.height,
                      child: PlaybackWait(
                        key: ValueKey(openRevision),
                        label: waiting,
                        poster: loadingPoster,
                        showPosterImmediately: _showOpeningPoster,
                      ),
                    ),
                  ),
              ],
            ),
            overlay: Stack(
              fit: StackFit.expand,
              children: [
                if (widget.poster case final poster?
                    when drama.id == widget.drama.id &&
                        !TheaterMotion.reduced(context))
                  Align(
                    alignment: alignment,
                    child: AspectRatio(
                      aspectRatio: aspect,
                      child: Hero(
                        tag: widget.drama.id,
                        createRectTween: TheaterMotion.posterPath,
                        flightShuttleBuilder: (_, animation, _, _, _) =>
                            FadeTransition(
                              opacity: ReverseAnimation(animation),
                              child: Image(
                                image: poster,
                                fit: BoxFit.cover,
                                excludeFromSemantics: true,
                                errorBuilder: (_, _, _) =>
                                    const SizedBox.shrink(),
                              ),
                            ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                if (!smallWindow) ...[
                  if (danmaku.enabled && danmaku.cues.isNotEmpty)
                    DanmakuOverlay(
                      position: timeline,
                      settings: danmaku,
                      rate:
                          playing &&
                              !opening &&
                              !seeking &&
                              !failed &&
                              !background &&
                              !player.state.buffering &&
                              !TheaterMotion.reduced(context)
                          ? player.state.rate
                          : 0,
                    ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    excludeFromSemantics: true,
                    onTap: _toggleControls,
                  ),
                  PlaybackTapZones(
                    pictureWidth: frameWidth,
                    onSeek: _seekBy,
                    child: GestureDetector(
                      key: const ValueKey('center-playback'),
                      behavior: HitTestBehavior.opaque,
                      onTap: _togglePlaying,
                      onDoubleTap: _toggleFullscreen,
                      child: Semantics(
                        button: true,
                        customSemanticsActions: {
                          CustomSemanticsAction(
                            label: context.tr(
                              '快退 5 秒',
                              '快退 5 秒',
                              'Back 5 seconds',
                            ),
                          ): () =>
                              _seekBy(-playbackStepMs),
                          CustomSemanticsAction(
                            label: context.tr(
                              '快进 5 秒',
                              '快進 5 秒',
                              'Forward 5 seconds',
                            ),
                          ): () =>
                              _seekBy(playbackStepMs),
                          CustomSemanticsAction(
                            label: showControls
                                ? context.tr(
                                    '隐藏播放控件',
                                    '隱藏播放控制項',
                                    'Hide playback controls',
                                  )
                                : context.tr(
                                    '显示播放控件',
                                    '顯示播放控制項',
                                    'Show playback controls',
                                  ),
                          ): _toggleControls,
                        },
                        label: playing
                            ? context.tr('暂停', '暫停', 'Pause')
                            : context.tr('播放', '播放', 'Play'),
                      ),
                    ),
                  ),
                  if (_jumpDirection case final direction?)
                    IgnorePointer(
                      child: Align(
                        alignment: Alignment(direction * .64, -.25),
                        child: PlaybackBadge(
                          leading: Icon(
                            direction < 0
                                ? Icons.fast_rewind_rounded
                                : Icons.fast_forward_rounded,
                          ),
                          label:
                              '${direction < 0 ? '−' : '+'}${playbackStepMs ~/ 1000} s',
                        ),
                      ),
                    ),
                  if (failed && !retryPending && !_recoveryPaused)
                    PlaybackFailure(
                      key: ValueKey(openRevision),
                      issue: _issue,
                      episodePage: _episodePage,
                      details: episode.playsHongguoApp
                          ? drama.hongguoDetails
                          : null,
                      retry: opening ? null : _togglePlaying,
                    ),
                  PlaybackChrome(
                    pictureWidth: frameWidth,
                    visible: showControls,
                    portrait: portrait,
                    videoAspectRatio: letterboxed ? aspect : null,
                    onWatchLandscape: letterboxed && !landscape
                        ? _toggleLandscape
                        : null,
                    title: drama.title,
                    episode: episodeLabel,
                    quickSetting:
                        portrait &&
                            canSelectQuality &&
                            widget.recommendations == null
                        ? TextButton.icon(
                            key: const ValueKey('playback-quality'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              foregroundColor: colors.onMedia,
                              backgroundColor: mediaQuery.highContrast
                                  ? colors.scrim
                                  : colors.mediaControl,
                              disabledForegroundColor: colors.onMedia
                                  .withValues(alpha: .7),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                            ),
                            onPressed: qualityAction,
                            icon:
                                switchingQuality &&
                                    !TheaterMotion.reduced(context)
                                ? const SizedBox.square(
                                    dimension: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.tune_rounded, size: 18),
                            label: Text(
                              quality ??
                                  context.tr('清晰度', '畫質', 'Video quality'),
                            ),
                          )
                        : null,
                    transport: controls,
                    onPickEpisode: _canChangeEpisode
                        ? () => _selectEpisode(rotate)
                        : null,
                    onNextRecommendation: _nextRecommendation != null
                        ? () => _stepEpisode(1)
                        : null,
                    onOpenCatalog: widget.recommendations != null
                        ? () => Navigator.maybePop(context)
                        : null,
                    back: playerActionButton(
                      context,
                      tooltip: MaterialLocalizations.of(context)
                          .backButtonTooltip,
                      onPressed: () => Navigator.maybePop(context),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                    actions: [
                      FavoriteButton(
                        library: widget.library,
                        id: drama.id,
                        dense: true,
                      ),
                      playerActionButton(
                        context,
                        tooltip: context.tr(
                          '接力续看',
                          '接力續看',
                          'Continue on another device',
                        ),
                        onPressed:
                            _currentHandoff != null ||
                                widget.onReceiveHandoff != null
                            ? () => unawaited(_openHandoff(rotate))
                            : null,
                        icon: const Icon(Icons.share_outlined),
                      ),
                      if (!portrait)
                        downloadButton(
                          widget.library.downloadCatalog,
                          drama: drama,
                          episode: episode,
                          rotated: rotate,
                          dense: true,
                        ),
                      if (!portrait)
                        playerActionButton(
                          context,
                          tooltip: isFullscreen
                              ? context.tr('退出全屏', '退出全螢幕', 'Exit fullscreen')
                              : context.tr('全屏播放', '全螢幕播放', 'Fullscreen'),
                          onPressed: _toggleFullscreen,
                          icon: Icon(
                            isFullscreen
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                          ),
                        ),
                      if (_mutedAutoplay)
                        playerActionButton(
                          context,
                          tooltip: context.tr('开启声音', '開啟聲音', 'Unmute'),
                          onPressed: _enableSound,
                          icon: const Icon(Icons.volume_off_rounded),
                        ),
                      PlaybackMenu<String>(
                        rotated: rotate,
                        onOpened: _reveal,
                        onSelected: (value) {
                          switch (value) {
                            case 'fit':
                              setState(() => fill = !fill);
                            case 'comments':
                              unawaited(_showDanmaku(rotate));
                            case 'landscape':
                              _toggleLandscape();
                            case 'pip':
                              unawaited(_enterSmallWindow());
                            case 'seasons':
                              _selectEpisode(rotate, selectSeasonFirst: true);
                            case 'rate':
                              _selectRate(rotate);
                            case 'quality':
                              _selectQuality(rotate);
                            case 'download':
                              unawaited(
                                showPlaybackDownloads(
                                  context,
                                  widget.library.downloadCatalog,
                                  drama: drama,
                                  episode: episode,
                                  rotated: rotate,
                                ),
                              );
                            case 'fullscreen':
                              _toggleFullscreen();
                            case 'hideControls':
                              _dismissControls();
                          }
                        },
                        items: (context) => [
                          if (portrait) ...[
                            PlaybackMenuAction(
                              value: 'rate',
                              label:
                                  '${context.tr('播放倍速', '播放倍速', 'Playback speed')} · ${_rateLabel(player.state.rate)}×',
                              icon: Icons.speed_rounded,
                              enabled: !opening,
                            ),
                            if (canSelectQuality)
                              PlaybackMenuAction(
                                value: 'quality',
                                label: quality == null
                                    ? context.tr('清晰度', '畫質', 'Video quality')
                                    : '${context.tr('清晰度', '畫質', 'Video quality')} · $quality',
                                icon: Icons.tune_rounded,
                                enabled: _canSelectQuality,
                              ),
                            PlaybackMenuAction(
                              value: 'fullscreen',
                              label: isFullscreen
                                  ? context.tr(
                                      '退出全屏',
                                      '退出全螢幕',
                                      'Exit fullscreen',
                                    )
                                  : context.tr('全屏播放', '全螢幕播放', 'Fullscreen'),
                              icon: isFullscreen
                                  ? Icons.fullscreen_exit_rounded
                                  : Icons.fullscreen_rounded,
                            ),
                          ],
                          if (seasons.length > 1)
                            PlaybackMenuAction(
                              value: 'seasons',
                              enabled: _canChangeEpisode,
                              icon: Icons.collections_bookmark_outlined,
                              label: context.tr('系列全季', '系列全季', 'All seasons'),
                            ),
                          PlaybackMenuAction(
                            value: 'fit',
                            icon: Icons.aspect_ratio_rounded,
                            label: fill
                                ? context.tr(
                                    '显示完整画面',
                                    '顯示完整畫面',
                                    'Fit to screen',
                                  )
                                : context.tr('铺满画面', '填滿畫面', 'Fill screen'),
                          ),
                          if (portrait)
                            PlaybackMenuAction(
                              value: 'download',
                              icon: Icons.download_outlined,
                              label: context.tr(
                                '离线下载',
                                '離線下載',
                                'Offline downloads',
                              ),
                            ),
                          PlaybackMenuAction(
                            value: 'comments',
                            icon: Icons.subtitles_outlined,
                            label: context.tr(
                              '弹幕设置',
                              '彈幕設定',
                              'On-screen comments',
                            ),
                          ),
                          if (handset || letterboxed || landscape)
                            PlaybackMenuAction(
                              value: 'landscape',
                              icon: Icons.screen_rotation_outlined,
                              label: landscape
                                  ? context.tr(
                                      '跟随设备方向',
                                      '跟隨裝置方向',
                                      'Follow device orientation',
                                    )
                                  : context.tr(
                                      '固定横屏',
                                      '固定橫向',
                                      'Lock landscape',
                                    ),
                            ),
                          if (supportsPip)
                            PlaybackMenuAction(
                              value: 'pip',
                              icon: Icons.picture_in_picture_alt_rounded,
                              label: context.tr(
                                '小窗播放',
                                '小窗播放',
                                'Picture-in-picture',
                              ),
                            ),
                          PlaybackMenuAction(
                            value: 'hideControls',
                            icon: Icons.visibility_off_outlined,
                            label: context.tr(
                              '隐藏播放控件',
                              '隱藏播放控制項',
                              'Hide playback controls',
                            ),
                          ),
                        ],
                      ),
                    ],
                    settings: [
                      if (!handset) ...[
                        IconButton(
                          tooltip: context.tr('上一集', '上一集', 'Previous episode'),
                          icon: const Icon(Icons.skip_previous_rounded),
                          onPressed:
                              _canStepEpisode && _adjacentEpisode(-1) != null
                              ? () => _stepEpisode(-1)
                              : null,
                        ),
                        IconButton(
                          tooltip: _nextRecommendation == null
                              ? context.tr('下一集', '下一集', 'Next episode')
                              : context.tr(
                                  '下一部推荐',
                                  '下一部推薦',
                                  'Next recommendation',
                                ),
                          icon: const Icon(Icons.skip_next_rounded),
                          onPressed: _stepPreview(1) != null
                              ? () => _stepEpisode(1)
                              : null,
                        ),
                      ],
                      Tooltip(
                        message: context.tr('播放倍速', '播放倍速', 'Playback speed'),
                        child: TextButton(
                          onPressed: opening ? null : () => _selectRate(rotate),
                          child: Text('${_rateLabel(player.state.rate)}×'),
                        ),
                      ),
                      if (canSelectQuality)
                        TextButton.icon(
                          key: const ValueKey('playback-quality'),
                          icon: const Icon(Icons.tune_rounded, size: 18),
                          label: Text(
                            quality ?? context.tr('清晰度', '畫質', 'Video quality'),
                          ),
                          onPressed: qualityAction,
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return PlaybackShortcuts(
      enabled: !smallWindow,
      onToggle: _togglePlaying,
      onEpisode: _stepWithinSeries,
      onSeek: _seekBy,
      onFullscreen: _toggleFullscreen,
      onControls: _toggleControls,
      onPicker: () => _selectEpisode(rotate),
      child: ColoredBox(color: colors.scrim, child: theater),
    );
  }

  bool get _canSelectQuality =>
      _canChangeEpisode &&
      mediaOpened &&
      !completed &&
      !failed &&
      !switchingQuality;

  Future<void> _selectQuality(bool rotated) async {
    if (!_canSelectQuality) return;
    final revision = openRevision;
    bool isCurrent() =>
        !closed &&
        !opening &&
        !seeking &&
        !background &&
        !completed &&
        !failed &&
        openRevision == revision;
    final choice = await showVideoQuality(
      context: context,
      player: player,
      episode: episode,
      source: cencSource,
      rotated: rotated,
    );
    if (choice == null || choice.selected || !isCurrent()) return;
    selectionFeedback();
    _reveal();
    setState(() => switchingQuality = true);
    try {
      if (choice.track case final track?) {
        if (player.state.tracks.video.contains(track)) {
          await player.setVideoTrack(track);
        }
        return;
      }
      PlaybackSource? replacement;
      if (choice.file == null) {
        replacement = await widget.openCenc(
          episode,
          null,
          PlaybackRequest(isCurrent, shortEdge: choice.shortEdge, exact: true),
        );
        if (replacement == null) throw StateError('Missing selected stream');
        if (!isCurrent() || dragging != null || choosingEpisode) {
          await closeCencPlayback(url: replacement.url);
          return;
        }
      }
      preferredShortEdge = choice.shortEdge;
      await _open(
        index,
        file: choice.file == null
            ? episode
            : drama.episodes[index].withEncoding(choice.file!),
        replacement: replacement,
        resumeMs: player.state.position.inMilliseconds,
        play: !pausedByUser && player.state.playing,
      );
    } catch (_) {
      if (mounted && isCurrent()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                '分辨率切换失败',
                '解析度切換失敗',
                'Could not change video quality',
              ),
            ),
          ),
        );
      }
    } finally {
      if (!closed && revision == openRevision) {
        setState(() => switchingQuality = false);
      }
    }
  }

  Future<void> _selectEpisode(
    bool rotated, {
    bool selectSeasonFirst = false,
  }) async {
    if (!_canChangeEpisode) return;
    _reveal();
    choosingEpisode = true;
    final series = drama;
    final picked =
        await showPlayerSheet<EpisodeChoice>(
          context: context,
          rotated: rotated,
          sidePanel: true,
          builder: (context) => CallbackShortcuts(
            bindings: {
              const SingleActivator(
                LogicalKeyboardKey.keyJ,
                includeRepeats: false,
              ): () =>
                  Navigator.maybePop(context),
            },
            child: Focus(
              autofocus: true,
              child: EpisodePicker(
                rotated: rotated,
                drama: series,
                current: index,
                seasons: widget.library.seasonsFor(series),
                editionsFor: widget.library.editionsFor,
                history: widget.library.history,
                descriptionFor: widget.library.descriptionFor,
                castFor: widget.library.castFor,
                selectSeasonFirst: selectSeasonFirst,
              ),
            ),
          ),
        ).whenComplete(() {
          choosingEpisode = false;
          _update();
        });
    if (!closed && picked == null && completed && !failed) {
      await _advance();
      return;
    }
    if (!closed &&
        !opening &&
        !choosingNext &&
        drama == series &&
        picked != null) {
      final next = picked.index;
      if (picked.season.id != drama.id || next != index) {
        await _open(next, series: picked.season);
      }
    }
  }

  String _rateLabel(double rate) =>
      rate == rate.roundToDouble() ? rate.toStringAsFixed(0) : rate.toString();

  Future<void> _selectRate(bool rotated) async {
    final rate = await showPlayerSheet<double>(
      context: context,
      rotated: rotated,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(title: Text(ctx.tr('播放倍速', '播放倍速', 'Playback speed'))),
          for (final speed in Preferences.playbackRates)
            ListTile(
              title: Text('${_rateLabel(speed)}×'),
              selected: speed == player.state.rate,
              trailing: speed == player.state.rate
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () => Navigator.pop(ctx, speed),
            ),
        ],
      ),
    );
    if (closed || rate == null || rate == player.state.rate) return;
    try {
      await player.setRate(rate);
      final prefs = widget.preferences;
      if (mounted && prefs != null) {
        await context.choosePreference(prefs, 'playbackRate', rate.toString());
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('倍速切换失败', '倍速切換失敗', 'Could not change playback speed'),
            ),
          ),
        );
      }
    }
  }
}
