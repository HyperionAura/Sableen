import 'dart:async';
import 'dart:math';

import 'episode_media.dart';
import 'hongguo_session.dart';
import 'playback_source.dart';
import 'src/rust/api/library.dart';

typedef ResolveNext = Future<EpisodeChoice?> Function(
  EpisodeChoice from,
  Set<String> played,
  bool Function() active,
);

/// A single session is transferred to the player on a hit. Each step reads
/// one bounded batch of ranges or a complete HLS segment.
abstract interface class BufferedMedia {
  PlaybackSource? get source;
  String get url;
  Future<bool> fill(int percent, {bool warmup = false});
  Future<void> close();
}

abstract interface class RetainableMedia implements BufferedMedia {
  bool get canRetain;
  void detach();
}

typedef PrepareMedia = Future<BufferedMedia?> Function(
  Episode,
  PlaybackRequest,
);

extension on EpisodeChoice {
  Episode get file => season.episodes[index];
  (String, String, String, String?) get identity =>
      (season.id, file.id, file.url, file.sha256);
}

class _Slot {
  _Slot(this.choice);
  final EpisodeChoice choice;
  BufferedMedia? media;
  Future<BufferedMedia?>? pending;
  Completer<BufferedMedia?>? _cancelTake;
  int covered = 0;
  int failedAt = 0;
  bool primed = false;
  bool deferred = false;
  bool retriedAfterCooldown = false;
  bool released = false;
  final age = Stopwatch()..start();

  bool get expired => age.elapsed >= const Duration(minutes: 5);

  void release() {
    if (released) return;
    released = true;
    _cancelTake?.complete(null);
    final owned = media;
    media = null;
    owned?.close().ignore();
  }

  Future<BufferedMedia?> take(Duration waitForSource) async {
    // Never wait for a percentage target. Only join an outstanding lookup.
    final resolving = pending;
    if (resolving != null && waitForSource > Duration.zero) {
      final cancellation = _cancelTake = Completer<BufferedMedia?>();
      await Future.any([resolving, cancellation.future])
          .timeout(waitForSource, onTimeout: () => null);
      _cancelTake = null;
    }
    final result = media;
    media = null;
    release();
    return result;
  }
}

class PlaybackPrefetch {
  PlaybackPrefetch({
    required this.resolve,
    required this.prepare,
    required this.canRun,
  });

  final ResolveNext resolve;
  final PrepareMedia prepare;
  final bool Function() canRun;
  final _slots = <_Slot>[];
  // A swipe during the recommendation intro can lead to a different series.
  // Only the release-order queue is allowed to drive automatic advancement.
  final _swipes = <_Slot>[];
  _Slot? _previous;
  _Slot? _claiming;
  EpisodeChoice? _current;
  Set<String> _played = {};
  int _edge = defaultPlaybackShortEdge;
  int _revision = 0;
  int _stage = 0;
  int _resolvedStage = 0;
  int? _runningRevision;
  _Slot? _writing;
  // A retired native operation can take time to return. Allow its replacement
  // to start, but never accumulate another batch on every rapid swipe.
  static const _maxInFlight = 2;
  int _lookups = 0;
  int _batches = 0;
  int _earlySlots = 0;
  int _aheadLimit = 3;
  final _clock = Stopwatch()..start();
  Duration? _appResumeAt;

  /// Public MP4s and already prepared sessions remain usable during a
  /// playback API cooldown. Preserve release order for automatic advance.
  void deferHongguo(Duration? delay) {
    final until = _clock.elapsed + (delay ?? const Duration(seconds: 5));
    if (until > (_appResumeAt ?? Duration.zero)) _appResumeAt = until;
  }

  EpisodeChoice? get next => _slots.firstOrNull?.choice;

  void keepPrevious(EpisodeChoice? choice) {
    if (_previous?.choice.identity == choice?.identity) return;
    if (_previous case final previous?) _release(previous);
    _previous = choice == null ? null : _Slot(choice);
  }

  void finishRecommendationIntro() => _clearSwipes();

  static int stage(int position, int duration) =>
      duration <= 0 || position * 2 < duration
      ? 0
      : position * 5 >= duration * 4
      ? 50
      : 30;

  /// Slide the queue on a normal advance or a skip within the prepared run.
  /// Any change of edition, file, or quality invalidates incompatible entries.
  Future<BufferedMedia?> select(
    EpisodeChoice choice,
    Set<String> played,
    int edge, {
    Duration waitForSource = const Duration(seconds: 2),
    EpisodeChoice? previous,
    EpisodeChoice? next,
    RetainableMedia? departing,
    bool recommendations = false,
  }) {
    _revision++;
    // A second swipe can supersede a lookup after it has left the queue.
    _claiming?.release();
    _claiming = null;
    _stage = _resolvedStage = 0;
    final oldChoice = _current;
    final sameQuality = edge == _edge;
    final previousHit =
        sameQuality &&
            _previous?.choice.identity == choice.identity &&
            _previous?.expired == false
        ? _previous
        : null;
    final retainedPrevious = sameQuality && previous != null
        ? [_previous, ..._slots, ..._swipes].nonNulls
              .where(
                (slot) =>
                    !slot.expired && slot.choice.identity == previous.identity,
              )
              .firstOrNull
        : null;
    _slots.remove(retainedPrevious);
    _swipes.remove(retainedPrevious);
    final oldPrevious = _previous;
    if (oldPrevious != null &&
        oldPrevious != retainedPrevious &&
        oldPrevious != previousHit) {
      _release(oldPrevious);
    }
    final keepDeparting =
        departing != null &&
        sameQuality &&
        oldChoice != null &&
        (oldChoice.identity == previous?.identity ||
            previousHit != null && oldChoice.identity == next?.identity);
    final outgoing = oldChoice != null && keepDeparting
        ? (_Slot(oldChoice)..media = departing)
        : null;
    if (departing != null) {
      departing.detach();
      if (outgoing == null) departing.close().ignore();
    }
    _previous =
        outgoing != null && outgoing.choice.identity == previous?.identity
        ? outgoing
        : retainedPrevious ?? (previous == null ? null : _Slot(previous));
    if (retainedPrevious != null && retainedPrevious != _previous) {
      _release(retainedPrevious);
    }
    final hit = sameQuality
        ? _slots.indexWhere((s) => s.choice.identity == choice.identity)
        : -1;
    final same = oldChoice?.identity == choice.identity && sameQuality;
    _current = choice;
    _played = {...played};
    final swipeHit = sameQuality
        ? _swipes.indexWhere(
            (s) => s.choice.identity == choice.identity && !s.expired,
          )
        : -1;
    _edge = edge;
    if (previousHit != null) {
      if (_writing == previousHit) _writing = null;
      if (next != null && oldChoice?.identity == next.identity) {
        final ahead = recommendations ? _swipes : _slots;
        if (recommendations) {
          _clearAutoplay();
        } else {
          _clearSwipes();
        }
        final resumed = outgoing ?? _Slot(next);
        ahead.insert(0, resumed);
        if (ahead.length > 3) _release(ahead.removeLast());
      } else {
        _clear();
      }
      return _take(previousHit, waitForSource);
    }
    if (swipeHit >= 0) {
      for (final retired in _swipes.take(swipeHit)) {
        _release(retired);
      }
      final swipe = _swipes[swipeHit];
      _swipes.removeRange(0, swipeHit + 1);
      if (_writing == swipe) _writing = null;
      _clearAutoplay();
      return _take(swipe, waitForSource);
    }
    _clearSwipes();
    if (hit < 0) {
      if (!same) _clear();
      return Future.value();
    }
    for (final slot in _slots.take(hit)) {
      _release(slot);
    }
    final slot = _slots[hit];
    _slots.removeRange(0, hit + 1);
    if (!_slots.contains(_writing)) _writing = null;
    if (!_slots.any((slot) => slot.pending != null)) _runningRevision = null;
    if (slot.expired) {
      slot.release();
      return Future.value();
    }
    return _take(slot, waitForSource);
  }

  Future<BufferedMedia?> _take(_Slot slot, Duration waitForSource) {
    if (slot.pending == null || waitForSource == Duration.zero) {
      return slot.take(waitForSource);
    }
    _claiming = slot;
    return slot.take(waitForSource).whenComplete(() {
      if (_claiming == slot) _claiming = null;
    });
  }

  void _clear() {
    _clearSwipes();
    _clearAutoplay();
  }

  void _release(_Slot slot) {
    if (_writing == slot) _writing = null;
    slot.release();
  }

  void _clearSwipes() {
    for (final slot in _swipes) {
      _release(slot);
    }
    _swipes.clear();
  }

  void _clearAutoplay() {
    if (_slots.contains(_writing)) _writing = null;
    for (final slot in _slots) {
      slot.release();
    }
    _slots.clear();
    // A retired lookup may still be waiting for a network timeout. It owns
    // no remaining slots and must not delay work for a new playback queue.
    _runningRevision = null;
  }

  void cancel() {
    _revision++;
    _claiming?.release();
    _claiming = null;
    _stage = _resolvedStage = 0;
    if (_previous case final previous?) _release(previous);
    _previous = null;
    _clear();
  }

  void update(
    int position,
    int duration, {
    EpisodeChoice? swipe,
    EpisodeChoice? followingSwipe,
    EpisodeChoice? thirdSwipe,
    bool allowFollowingSwipe = true,
    bool stageEpisodes = true,
    List<EpisodeChoice> earlyEpisodes = const [],
    bool warmPrevious = false,
  }) {
    _stage = stageEpisodes ? stage(position, duration) : 0;
    final limit = allowFollowingSwipe ? 3 : 1;
    if (limit > _aheadLimit) _resolvedStage = 0;
    _aheadLimit = limit;
    if (_previous case final previous? when previous.expired) {
      _release(previous);
      _previous = _Slot(previous.choice);
    }
    if (_current == null || !canRun()) return;
    if (_appResumeAt case final until? when _clock.elapsed >= until) {
      _appResumeAt = null;
      for (final slot in [..._slots, ..._swipes, ?_previous]) {
        if (!slot.deferred) continue;
        slot.deferred = false;
        // One speculative retry per slot. Persistent empty responses must
        // leave a gap for the next foreground lookup after the wait expires.
        if (slot.retriedAfterCooldown) continue;
        slot.retriedAfterCooldown = true;
        slot.failedAt = 0;
        _resolvedStage = 0;
      }
    }
    _earlySlots = earlyEpisodes.length;
    if (_earlySlots > 0) {
      if (_stage == 0) _stage = 10;
      for (final (i, choice) in earlyEpisodes.indexed) {
        if (i >= 3 ||
            i < _slots.length && _slots[i].choice.identity != choice.identity) {
          break;
        }
        if (i == _slots.length) {
          final prepared = _swipes
              .where((s) => !s.expired && s.choice.identity == choice.identity)
              .firstOrNull;
          if (prepared != null) _swipes.remove(prepared);
          _slots.add(prepared ?? _Slot(choice));
          _resolvedStage = 0;
        }
      }
      _clearSwipes();
    }
    if (_previous case final previous? when warmPrevious) {
      final nearest = _slots.firstOrNull ?? _swipes.firstOrNull;
      final closestAttempted = nearest == null
          ? swipe == null && earlyEpisodes.isEmpty
          : nearest.primed || nearest.failedAt > 0;
      if (closestAttempted &&
          _writing == null &&
          _runningRevision == null &&
          !_swipes.any((slot) => slot.pending != null) &&
          !previous.expired &&
          previous.failedAt == 0) {
        _prime(previous);
      }
    }
    if (_stage == 0) {
      if (duration <= 0) return;
      final next = _slots.firstOrNull;
      if (next != null) {
        // The previous episode can end while its first buffer is filling.
        // A later slot may have a resolved source but no media bytes yet.
        if (next.choice.identity == swipe?.identity &&
            next.media != null &&
            !next.expired &&
            next.failedAt == 0) {
          _primeBlock(next);
        }
      } else if (_runningRevision == null) {
        _primeSwipes(swipe, followingSwipe, thirdSwipe);
      }
      return;
    }
    if (_runningRevision == null && _slots.any((s) => s.expired)) {
      for (var i = 0; i < _slots.length; i++) {
        final slot = _slots[i];
        if (!slot.expired) continue;
        if (_writing == slot) _writing = null;
        slot.release();
        _slots[i] = _Slot(slot.choice);
      }
      _resolvedStage = 0;
    }
    _fillReady();
    if (_runningRevision != null ||
        _resolvedStage >= _stage ||
        _lookups >= _maxInFlight) {
      return;
    }
    final revision = _revision;
    _runningRevision = revision;
    unawaited(
      _resolveQueue(revision).whenComplete(() {
        if (_runningRevision == revision) _runningRevision = null;
      }),
    );
  }

  // Keep one source lookup and one media batch in flight. Both use the
  // nearest eligible target first and survive advancing within the window.
  void _primeSwipes(
    EpisodeChoice? first,
    EpisodeChoice? second,
    EpisodeChoice? third,
  ) {
    final choices = [
      if (first != null && first.identity != _current!.identity) first,
      if (second != null &&
          second.identity != first?.identity &&
          second.identity != _current!.identity)
        second,
      if (third != null &&
          third.identity != first?.identity &&
          third.identity != second?.identity &&
          third.identity != _current!.identity)
        third,
    ];
    if (choices.length != _swipes.length ||
        choices.indexed.any(
          (item) =>
              _swipes[item.$1].expired ||
              _swipes[item.$1].choice.identity != item.$2.identity,
        )) {
      final retained = [
        for (final choice in choices)
          _swipes
                  .where(
                    (s) => !s.expired && s.choice.identity == choice.identity,
                  )
                  .firstOrNull ??
              _Slot(choice),
      ];
      for (final slot in _swipes) {
        if (!retained.contains(slot)) _release(slot);
      }
      _swipes
        ..clear()
        ..addAll(retained);
    }
    _fillSwipes();
    if (_previous?.pending != null || _swipes.any((s) => s.pending != null)) {
      return;
    }
    for (final slot in _swipes.take(_aheadLimit)) {
      if (slot.failedAt > 0 || slot.primed) continue;
      if (slot.media == null) {
        _prime(slot);
        return;
      }
    }
  }

  void _fillSwipes() {
    if (_writing != null || _stage != 0 || !canRun()) return;
    for (final slot in _swipes.take(_aheadLimit)) {
      if (slot.failedAt > 0 || slot.primed || slot.media == null) continue;
      _primeBlock(slot);
      return;
    }
  }

  void _prime(_Slot slot) {
    if (slot.primed || slot.pending != null) return;
    if (slot.media != null) {
      _primeBlock(slot);
      return;
    }
    if (_lookups >= _maxInFlight) return;
    slot.pending = _prepare(slot, warmup: true).whenComplete(() {
      slot.pending = null;
      if (slot.media == null) {
        slot.failedAt = 10;
      } else if (_previous == slot && canRun()) {
        _primeBlock(slot);
      } else if (_swipes.contains(slot)) {
        _fillSwipes();
      }
    });
  }

  void _primeBlock(_Slot slot) {
    if (_writing != null || slot.primed || _batches >= _maxInFlight) return;
    _writing = slot;
    unawaited(_fill(slot, 10, warmup: true));
  }

  // Resolve one source at a time while an earlier episode is filling. A slow
  // lookup must not prevent the 80% upgrade of an already usable prefix.
  Future<void> _resolveQueue(int revision) async {
    bool active() => revision == _revision && _stage > 0 && canRun();
    while (active()) {
      final stage = _stage;
      final limit = _aheadLimit;
      for (var i = 0; i < min(limit, _aheadLimit); i++) {
        if (!active()) return;
        if (_stage != stage) break;
        if (stage == 10 && i >= min(_earlySlots, _slots.length)) break;
        if (i == _slots.length) {
          // Finding the next season can itself fetch an entire episode list.
          if (_lookups >= _maxInFlight) return;
          final from = _slots.lastOrNull?.choice ?? _current!;
          final played = {..._played};
          for (final slot in _slots) {
            played.remove(slot.choice.season.id);
            played.add(slot.choice.season.id);
          }
          EpisodeChoice? choice;
          _lookups++;
          try {
            choice = await resolve(from, played, active);
          } catch (_) {
            // The foreground continuation can retry a failed catalog lookup.
          } finally {
            _lookups--;
          }
          if (!active()) return;
          final swipe = _swipes
              .where((s) => !s.expired && s.choice.identity == choice?.identity)
              .firstOrNull;
          for (final other in _swipes) {
            if (other != swipe) _release(other);
          }
          _swipes.clear();
          if (choice == null ||
              choice.identity == _current!.identity ||
              _slots.any((slot) => slot.choice.identity == choice!.identity)) {
            break;
          }
          _slots.add(swipe ?? _Slot(choice));
        }
        final slot = _slots[i];
        final target = max(10, stage - 10 * i);
        // Joining a warmup that straddles the threshold must not consume
        // the normal stage's attempt if the speculative request fails.
        if (slot.pending != null) {
          await slot.pending;
          if (!active()) return;
          if (_stage != stage) break;
        }
        if (slot.media != null) {
          _fillReady();
          continue;
        }
        if (slot.failedAt >= target) continue;
        if (_previous?.pending case final previousLookup?) {
          await previousLookup;
          if (!active()) return;
          if (_stage != stage) break;
        }
        if (_lookups >= _maxInFlight) return;
        slot.pending = _prepare(slot, warmup: stage == 10);
        await slot.pending;
        slot.pending = null;
        if (slot.media == null) slot.failedAt = target;
        if (!active()) return;
        _fillReady();
      }
      if (active() && _stage == stage && limit == _aheadLimit) {
        _resolvedStage = stage;
        return;
      }
    }
  }

  // Only one batch feeds the current queue. Recheck priority after each so
  // seeking, pausing and sliding the queue take effect at the next boundary.
  void _fillReady() {
    if (_writing != null ||
        _batches >= _maxInFlight ||
        _stage == 0 ||
        !canRun()) {
      return;
    }
    for (var i = 0; i < min(_slots.length, _aheadLimit); i++) {
      if (_stage == 10 && i >= _earlySlots) break;
      final slot = _slots[i];
      final target = max(10, _stage - 10 * i);
      if (slot.media == null ||
          (_stage == 10 && slot.primed) ||
          slot.covered >= target ||
          slot.failedAt >= target) {
        continue;
      }
      _writing = slot;
      unawaited(_fill(slot, target, warmup: _stage == 10));
      return;
    }
  }

  Future<void> _fill(_Slot slot, int target, {bool warmup = false}) async {
    slot.primed = true;
    _batches++;
    try {
      if (await slot.media!.fill(target, warmup: warmup)) slot.covered = target;
    } catch (_) {
      // Keep partial ranges usable and let the next stage try again.
      slot.failedAt = target;
    } finally {
      _batches--;
    }
    if (_writing != slot) return;
    _writing = null;
    _fillReady();
    _fillSwipes();
  }

  Future<BufferedMedia?> _prepare(_Slot slot, {bool warmup = false}) async {
    final file = slot.choice.file;
    final usesApp = file.needsHongguoAppStream && !file.hasHongguoPublicVideo;
    final publication = slot.choice.season.publicationOf(
      file,
      hint: slot.choice.index,
    );
    final publicOnly = usesApp && _appResumeAt != null;
    if (publicOnly) {
      slot.deferred = true;
      if (publication?.number != 1 || file.url.isNotEmpty) return null;
    }
    _lookups++;
    try {
      final result = await prepare(
        file,
        PlaybackRequest(
          () => !slot.released,
          shortEdge: _edge,
          warmup: warmup,
          prefetch: true,
          publication: publication,
          publicOnly: publicOnly,
        ),
      );
      if (slot.released) {
        await result?.close();
        return null;
      }
      return slot.media = result;
    } catch (error) {
      if (usesApp && !slot.released && isHongguoIdentityLimited(error)) {
        slot.deferred = true;
        deferHongguo(hongguoCooldown(error));
      }
      return null;
    } finally {
      _lookups--;
    }
  }
}
