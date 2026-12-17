import 'package:flutter/foundation.dart' show visibleForTesting;

/// Minimum interval between automatic guest-device rotations.
const hongguoDeviceRotationInterval = Duration(seconds: 30);

/// Allows at most one automatic rotation per [hongguoDeviceRotationInterval].
/// Acquiring the slot is synchronous, so concurrent playback requests cannot
/// both rotate the installation.
class HongguoDeviceRotation {
  HongguoDeviceRotation({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  DateTime? _lastAttempt;

  bool tryAcquire() {
    final now = _clock();
    final last = _lastAttempt;
    if (last != null) {
      final elapsed = now.difference(last);
      if (!elapsed.isNegative && elapsed < hongguoDeviceRotationInterval) {
        return false;
      }
    }
    _lastAttempt = now;
    return true;
  }

  void reset() => _lastAttempt = null;
}

final hongguoDeviceRotation = HongguoDeviceRotation();

/// Clears the process-wide rotation throttle. Intended for tests.
@visibleForTesting
void resetHongguoDeviceRotationForTest() => hongguoDeviceRotation.reset();

/// Runs [attempt] and retries once with a rotated guest after a device-level
/// limit. Retry failures are returned directly; rotation failures preserve the
/// original limit error so existing fallback paths keep working.
Future<T> withHongguoDeviceRotation<T>({
  required Future<T> Function() attempt,
  required Future<void> Function() rotate,
  required bool Function(Object error) isLimited,
  bool Function(Object error)? isCancelled,
  HongguoDeviceRotation? rotation,
}) async {
  try {
    return await attempt();
  } catch (error, stackTrace) {
    final gate = rotation ?? hongguoDeviceRotation;
    if (!isLimited(error) || !gate.tryAcquire()) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    try {
      await rotate();
    } catch (rotateError, rotateStack) {
      if (isCancelled?.call(rotateError) ?? false) {
        Error.throwWithStackTrace(rotateError, rotateStack);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    return attempt();
  }
}
