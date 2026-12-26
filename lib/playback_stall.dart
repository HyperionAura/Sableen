enum StallAction { wait, reopen, stop }

/// Samples the decoder's playhead and buffered end using a monotonic clock.
class PlaybackStall {
  static const decoderTimeout = Duration(seconds: 8);
  static const networkTimeout = Duration(seconds: 16);
  static const _maxStationary = Duration(seconds: 30);
  static const _stablePlayback = Duration(seconds: 20);
  int _retries = 0;
  bool _waitedForSource = false;
  Duration? _lastMovement;
  Duration? _lastProgress;
  Duration? _advancingSince;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;

  void suspend() {
    _lastProgress = null;
    _lastMovement = null;
    _advancingSince = null;
  }

  Duration get retryDelay => Duration(seconds: _retries);
  int get retries => _retries;

  // A cooldown can interrupt a decoder recovery. Waiting for the provider
  // must not use the final attempt to reopen a broken media connection.
  bool requestSourceRetry(Duration delay) {
    if (_waitedForSource ||
        delay < const Duration(seconds: 1) ||
        delay > const Duration(minutes: 2)) {
      return false;
    }
    suspend();
    _waitedForSource = true;
    return true;
  }

  StallAction requestRetry() {
    suspend();
    if (_retries >= 2) return StallAction.stop;
    _retries++;
    return StallAction.reopen;
  }

  StallAction observe(
    Duration now,
    Duration position,
    Duration buffered, {
    required bool waitingForData,
  }) {
    final last = _lastProgress;
    if (last == null || position > _position) {
      // Only steady forward play restores the retry budget. Reopening,
      // buffering, pausing or seeking cannot extend a failing attempt.
      if ((_retries > 0 || _waitedForSource) &&
          last != null &&
          !waitingForData &&
          now - last <= const Duration(seconds: 2)) {
        _advancingSince ??= last;
        if (now - _advancingSince! >= _stablePlayback) {
          _retries = 0;
          _waitedForSource = false;
        }
      } else {
        _advancingSince = null;
      }
      _position = position;
      _buffered = buffered;
      _lastProgress = now;
      _lastMovement = now;
      return StallAction.wait;
    }
    _advancingSince = null;
    // A demuxer can keep reading ahead while the video clock stays stuck.
    if (now - _lastMovement! >= _maxStationary) return requestRetry();
    // Small buffered-range fluctuations can occur without fresh media data.
    if (waitingForData && buffered >= _buffered + const Duration(seconds: 1)) {
      _buffered = buffered;
      _lastProgress = now;
      return StallAction.wait;
    }
    final limit = waitingForData ? networkTimeout : decoderTimeout;
    if (now - _lastProgress! < limit) return StallAction.wait;
    return requestRetry();
  }
}
