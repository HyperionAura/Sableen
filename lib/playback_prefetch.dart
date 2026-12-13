import 'dart:async';

import 'episode_media.dart';
import 'playback_source.dart';
import 'src/rust/api/library.dart';

typedef ResolveNext = Future<EpisodeChoice?> Function(
  EpisodeChoice from,
  Set<String> played,
  bool Function() active,
);

/// A single session is transferred to the player on a hit. Each step reads
/// one bounded range or a complete HLS segment, never another decoder.
abstract interface class BufferedMedia {
  PlaybackSource? get source;
  String get url;
  Future<bool> fill(int percent);
  Future<void> close();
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
  int covered = 0;
  int failedAt = 0;
  bool released = false;
  final age = Stopwatch()..start();

  bool get expired => age.elapsed >= const Duration(minutes: 5);

  void release() {
    released = true;
    final owned = media;
    media = null;
    owned?.close().ignore();
  }

  Future<BufferedMedia?> take() async {
    // Never wait for a percentage target. Only join an outstanding lookup.
    final resolving = pending;
    if (resolving != null) {
      await resolving.timeout(
        const Duration(seconds: 2),
        onTimeout: () => null,
      );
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
  EpisodeChoice? _current;
  Set<String> _played = {};
  int _edge = 0;
  int _revision = 0;
  int _stage = 0;
  int _resolvedStage = 0;
  int? _runningRevision;
  _Slot? _writing;

  EpisodeChoice? get next => _slots.firstOrNull?.choice;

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
    int edge,
  ) {
    _revision++;
    _stage = _resolvedStage = 0;
    final hit = edge == _edge
        ? _slots.indexWhere((s) => s.choice.identity == choice.identity)
        : -1;
    final same = _current?.identity == choice.identity && edge == _edge;
    _current = choice;
    _played = {...played};
    _edge = edge;
    if (hit < 0) {
      if (!same) _clear();
      return Future.value();
    }
    for (final slot in _slots.take(hit)) {
      slot.release();
    }
    final slot = _slots[hit];
    _slots.removeRange(0, hit + 1);
    if (!_slots.contains(_writing)) _writing = null;
    if (!_slots.any((slot) => slot.pending != null)) _runningRevision = null;
    if (slot.expired) {
      slot.release();
      return Future.value();
    }
    return slot.take();
  }

  void _clear() {
    for (final slot in _slots) {
      slot.release();
    }
    _slots.clear();
    _writing = null;
    // A retired lookup may still be waiting for a network timeout. It owns
    // no remaining slots and must not delay work for a new playback queue.
    _runningRevision = null;
  }

  void cancel() {
    _revision++;
    _stage = _resolvedStage = 0;
    _clear();
  }

  void update(int position, int duration) {
    _stage = stage(position, duration);
    if (_stage == 0 || _current == null || !canRun()) return;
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
    if (_runningRevision != null || _resolvedStage >= _stage) return;
    final revision = _revision;
    _runningRevision = revision;
    unawaited(
      _resolveQueue(revision).whenComplete(() {
        if (_runningRevision == revision) _runningRevision = null;
      }),
    );
  }

  // Resolve one source at a time while an earlier episode is filling. A slow
  // lookup must not prevent the 80% upgrade of an already usable prefix.
  Future<void> _resolveQueue(int revision) async {
    bool active() => revision == _revision && _stage > 0 && canRun();
    while (active()) {
      final stage = _stage;
      for (var i = 0; i < 3; i++) {
        if (!active()) return;
        if (_stage != stage) break;
        if (i == _slots.length) {
          final from = _slots.lastOrNull?.choice ?? _current!;
          final played = {..._played};
          for (final slot in _slots) {
            played.remove(slot.choice.season.id);
            played.add(slot.choice.season.id);
          }
          EpisodeChoice? choice;
          try {
            choice = await resolve(from, played, active);
          } catch (_) {
            // The foreground continuation can retry a failed catalog lookup.
          }
          if (!active()) return;
          if (choice == null ||
              choice.identity == _current!.identity ||
              _slots.any((slot) => slot.choice.identity == choice!.identity)) {
            break;
          }
          _slots.add(_Slot(choice));
        }
        final slot = _slots[i];
        final target = stage - 10 * i;
        if (slot.media != null || slot.failedAt >= target) continue;
        slot.pending = _prepare(slot);
        await slot.pending;
        slot.pending = null;
        if (!active()) return;
        if (slot.media == null) slot.failedAt = target;
        _fillReady();
      }
      if (active() && _stage == stage) {
        _resolvedStage = stage;
        return;
      }
    }
  }

  // Only one media block is in flight. Recheck priority after each block so
  // seeking, pausing and sliding the queue take effect at the next boundary.
  void _fillReady() {
    if (_writing != null || _stage == 0 || !canRun()) return;
    for (var i = 0; i < _slots.length; i++) {
      final slot = _slots[i];
      final target = _stage - 10 * i;
      if (slot.media == null ||
          slot.covered >= target ||
          slot.failedAt >= target) {
        continue;
      }
      _writing = slot;
      unawaited(_fill(slot, target));
      return;
    }
  }

  Future<void> _fill(_Slot slot, int target) async {
    try {
      if (await slot.media!.fill(target)) slot.covered = target;
    } catch (_) {
      // Keep partial ranges usable and let the next stage try again.
      slot.failedAt = target;
    }
    if (_writing != slot) return;
    _writing = null;
    _fillReady();
  }

  Future<BufferedMedia?> _prepare(_Slot slot) async {
    try {
      final result = await prepare(
        slot.choice.file,
        PlaybackRequest(() => !slot.released, shortEdge: _edge),
      );
      if (slot.released) {
        await result?.close();
        return null;
      }
      return slot.media = result;
    } catch (_) {
      return null;
    }
  }
}
