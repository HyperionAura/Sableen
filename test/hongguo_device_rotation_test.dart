import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/hongguo_device_rotation.dart';
import 'package:sableen/hongguo_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Disk extends Fake implements SharedPreferencesAsync {
  final values = <String, String>{};

  @override
  Future<String?> getString(String key) async => values[key];

  @override
  Future<void> setString(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }
}

void main() {
  test('a local delay does not imply an HTTP 429', () {
    const base = 'RATE_LIMIT_COOLDOWN: retry in 60 seconds';
    expect(hongguoBackoff(base)?.cause, HongguoBackoff.local);
    expect(
      hongguoBackoff('$base (empty playback response)')?.cause,
      HongguoBackoff.empty,
    );
    expect(
      hongguoBackoff('$base (HTTP 429)')?.cause,
      HongguoBackoff.rateLimited,
    );
    expect(
      hongguoBackoff('$base (HTTP 503)')?.cause,
      HongguoBackoff.retryAfter,
    );
    expect(hongguoBackoff('$base (HTTP 429) extra'), isNull);
  });

  test('only explicit native cooldowns supply a playback delay', () {
    for (final kind in ['HTTP 429', 'empty playback response']) {
      expect(
        hongguoCooldown('RATE_LIMIT_COOLDOWN: retry in 60 seconds ($kind)'),
        const Duration(minutes: 1),
      );
    }
    expect(
      hongguoCooldown('RATE_LIMIT_COOLDOWN: retry in 61 seconds'),
      const Duration(seconds: 61),
    );
    expect(
      hongguoCooldown('RATE_LIMIT_COOLDOWN: retry in 3600 seconds'),
      const Duration(hours: 1),
    );
    for (final error in [
      'RATE_LIMIT_COOLDOWN: HTTP 429',
      'RATE_LIMIT_COOLDOWN: retry in 0 seconds',
      'RATE_LIMIT_COOLDOWN: retry in 999999999999999999999 seconds',
      'BUSINESS_REJECTED 110001: retry in 10 seconds',
      StateError('Cancelled'),
    ]) {
      expect(hongguoCooldown(error), isNull);
    }
  });

  test('A limited guest rotates once, persists the new device and retries the episode', () async {
    final disk = _Disk();
    final session = HongguoSession(disk);
    await session.load((_) async => 'device-a');
    final seen = <String>[];
    var rotations = 0;
    Future<String> attempt() async {
      final profile = await session.load((_) async => fail('Guest lost'));
      seen.add(profile);
      if (profile != 'device-b') {
        throw 'EMPTY_RESPONSE: Hongguo returned no playback model';
      }
      return 'stream';
    }

    final result = await withHongguoDeviceRotation<String>(
      attempt: attempt,
      rotate: () async {
        rotations++;
        await session.rotate('device-a', (profile) async {
          expect(profile, 'device-a');
          return 'device-b';
        });
      },
      isLimited: isHongguoIdentityLimited,
      rotation: HongguoDeviceRotation(),
    );
    expect(result, 'stream');
    expect(rotations, 1);
    expect(seen, ['device-a', 'device-b']);
    expect(disk.values.values.single, 'device-b');
  });

  test(
    'Concurrent replacements and stale failures reuse the latest guest',
    () async {
      final disk = _Disk();
      final session = HongguoSession(disk);
      await session.load((_) async => 'device-a');
      final next = Completer<String>();
      final first = session.rotate('device-a', (_) => next.future);
      final following = session.rotate(
        'device-a',
        (_) async => fail('Duplicate rotation'),
      );
      expect(await session.load((_) async => fail('Guest lost')), 'device-a');
      next.complete('device-b');
      expect(await Future.wait([first, following]), ['device-b', 'device-b']);
      expect(
        await session.rotate(
          'device-a',
          (_) async => fail('Obsolete rotation'),
        ),
        'device-b',
      );
      expect(disk.values.values.single, 'device-b');
    },
  );

  test(
    'Rotation failures keep the original limit error for fallback',
    () async {
      var attempts = 0;
      await expectLater(
        withHongguoDeviceRotation<void>(
          attempt: () async {
            attempts++;
            throw 'EMPTY_RESPONSE: Hongguo returned no playback model';
          },
          rotate: () async => throw Exception('registration offline'),
          isLimited: isHongguoIdentityLimited,
          rotation: HongguoDeviceRotation(),
        ),
        throwsA('EMPTY_RESPONSE: Hongguo returned no playback model'),
      );
      expect(attempts, 1);
    },
  );

  test('A failed retry does not rotate a second time', () async {
    var attempts = 0;
    var rotations = 0;
    await expectLater(
      withHongguoDeviceRotation<void>(
        attempt: () async {
          attempts++;
          throw 'BUSINESS_REJECTED 110001: rejected';
        },
        rotate: () async => rotations++,
        isLimited: isHongguoIdentityLimited,
        rotation: HongguoDeviceRotation(),
      ),
      throwsA('BUSINESS_REJECTED 110001: rejected'),
    );
    expect(attempts, 2);
    expect(rotations, 1);
  });

  test('Only an empty identity response permits foreground rotation', () {
    for (final error in [
      'EMPTY_RESPONSE: empty',
      'RATE_LIMIT_COOLDOWN: retry in 5 seconds (empty playback response)',
      'RATE_LIMIT_COOLDOWN: retry in 60 seconds (empty playback response)',
      'BUSINESS_REJECTED 110001: rejected',
      'BUSINESS_REJECTED 263175: rejected',
      'BUSINESS_REJECTED 263176: rejected',
    ]) {
      expect(shouldRotateHongguoGuest(error), isTrue, reason: error);
    }
    for (final error in [
      'RATE_LIMIT_COOLDOWN: retry in 60 seconds',
      'RATE_LIMIT_COOLDOWN: retry in 60 seconds (HTTP 429)',
      'RATE_LIMIT_COOLDOWN: retry in 60 seconds (HTTP 503)',
      'RATE_LIMIT_COOLDOWN: retry in 999999999999 seconds (HTTP 429)',
      'RATE_LIMIT_COOLDOWN: malformed',
      'Hongguo playback HTTP 401',
      'Hongguo playback HTTP 403',
      'Hongguo playback HTTP 500',
      'Series payload rejected',
      StateError('Cancelled'),
    ]) {
      expect(shouldRotateHongguoGuest(error), isFalse, reason: '$error');
    }
  });

  test(
    'Foreground empty cooldown rotates once while HTTP 429 does not',
    () async {
      var rotations = 0;
      Future<void> limited(String error) => withHongguoDeviceRotation<void>(
        attempt: () async => throw error,
        rotate: () async => rotations++,
        isLimited: shouldRotateHongguoGuest,
        rotation: HongguoDeviceRotation(),
      );
      await expectLater(
        limited('RATE_LIMIT_COOLDOWN: retry in 60 seconds (HTTP 429)'),
        throwsA(isA<String>()),
      );
      expect(rotations, 0);
      await expectLater(
        limited(
          'RATE_LIMIT_COOLDOWN: retry in 60 seconds (empty playback response)',
        ),
        throwsA(isA<String>()),
      );
      expect(rotations, 1);
    },
  );

  test('Only device-level errors trigger rotation', () async {
    for (final error in [
      'BUSINESS_REJECTED 110002: unrelated',
      'HTTP 500',
      'Series payload rejected',
    ]) {
      var rotations = 0;
      await expectLater(
        withHongguoDeviceRotation<void>(
          attempt: () async => throw error,
          rotate: () async => rotations++,
          isLimited: isHongguoIdentityLimited,
          rotation: HongguoDeviceRotation(),
        ),
        throwsA(error),
      );
      expect(rotations, 0);
      expect(isHongguoIdentityLimited(error), isFalse);
    }
    for (final error in [
      'EMPTY_RESPONSE: empty',
      'RATE_LIMIT_COOLDOWN: retry in 60 seconds',
      'BUSINESS_REJECTED 110001: rejected',
      'BUSINESS_REJECTED 263175: rejected',
    ]) {
      expect(isHongguoIdentityLimited(error), isTrue);
    }
  });

  test(
    'Cancellation raised during rotation is not hidden by the limit error',
    () async {
      await expectLater(
        withHongguoDeviceRotation<void>(
          attempt: () async => throw 'EMPTY_RESPONSE: empty',
          rotate: () async => throw StateError('Playback request superseded'),
          isLimited: isHongguoIdentityLimited,
          isCancelled: (error) => error is StateError,
          rotation: HongguoDeviceRotation(),
        ),
        throwsA(isA<StateError>()),
      );
    },
  );

  test(
    'Automatic rotation is throttled to 30 seconds and reset for tests',
    () async {
      var now = DateTime(2026, 1, 1, 12);
      final clock = HongguoDeviceRotation(clock: () => now);
      var rotations = 0;
      Future<void> limited() => withHongguoDeviceRotation<void>(
        attempt: () async => throw 'RATE_LIMIT_COOLDOWN: retry in 60 seconds',
        rotate: () async => rotations++,
        isLimited: isHongguoIdentityLimited,
        rotation: clock,
      );

      await expectLater(limited(), throwsA(isA<String>()));
      expect(rotations, 1);
      await expectLater(limited(), throwsA(isA<String>()));
      expect(rotations, 1, reason: 'the 30-second window is still active');
      now = now.add(const Duration(seconds: 29));
      await expectLater(limited(), throwsA(isA<String>()));
      expect(rotations, 1);
      now = now.add(const Duration(seconds: 1));
      await expectLater(limited(), throwsA(isA<String>()));
      expect(rotations, 2);

      resetHongguoDeviceRotationForTest();
      addTearDown(resetHongguoDeviceRotationForTest);
      var globalRotations = 0;
      Future<void> globalLimited() => withHongguoDeviceRotation<void>(
        attempt: () async => throw 'EMPTY_RESPONSE: empty',
        rotate: () async => globalRotations++,
        isLimited: isHongguoIdentityLimited,
      );
      await expectLater(globalLimited(), throwsA(isA<String>()));
      expect(globalRotations, 1);
      await expectLater(globalLimited(), throwsA(isA<String>()));
      expect(globalRotations, 1);
      resetHongguoDeviceRotationForTest();
      await expectLater(globalLimited(), throwsA(isA<String>()));
      expect(globalRotations, 2);
    },
  );
}
