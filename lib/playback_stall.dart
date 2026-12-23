enum StallAction { wait, reopen, stop }

/// Samples the decoder's playhead and buffered end using a monotonic clock.
class PlaybackStall {
  static const decoderTimeout = Duration(seconds: 8);
  static const networkTimeout = Duration(seconds: 16);
  int _retries = 0;
  Duration? _lastProgress;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;

  void suspend() => _lastProgress = null;

  Duration get retryDelay => Duration(seconds: _retries);

  StallAction requestRetry() {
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
    if (_lastProgress == null || position > _position) {
      _position = position;
      _buffered = buffered;
      _lastProgress = now;
      return StallAction.wait;
    }
    // Small buffered-range fluctuations can occur without fresh media data.
    if (waitingForData && buffered >= _buffered + const Duration(seconds: 1)) {
      _buffered = buffered;
      _lastProgress = now;
      return StallAction.wait;
    }
    final limit = waitingForData ? networkTimeout : decoderTimeout;
    if (now - _lastProgress! < limit) return StallAction.wait;
    suspend();
    return requestRetry();
  }
}
