import 'package:shared_preferences/shared_preferences.dart';

import 'src/rust/api/hongguo.dart';

final hongguoOrigin = Uri.https('api5-normal-sinfonlinea.fqnovel.com', '/');
final hongguoSession = HongguoSession(SharedPreferencesAsync());

Future<String> loadHongguoProfile(String route) => hongguoSession.load(
  (saved) => ensureHongguoProfile(profileJson: saved, proxyRoute: route),
);

bool isHongguoIdentityLimited(Object error) {
  if (error is! String) return false;
  if (error.startsWith('EMPTY_RESPONSE:') ||
      error.startsWith('RATE_LIMIT_COOLDOWN:')) {
    return true;
  }
  return error.startsWith('BUSINESS_REJECTED 110001:') ||
      error.startsWith('BUSINESS_REJECTED 263175:') ||
      error.startsWith('BUSINESS_REJECTED 263176:');
}

enum HongguoBackoff { local, empty, rateLimited, retryAfter }

/// Only the response that started the cooldown carries a cause. A local
/// rejection during that interval carries just the rounded remaining delay.
({Duration delay, HongguoBackoff cause})? hongguoBackoff(Object error) {
  if (error is! String) return null;
  final match = RegExp(
    r'^RATE_LIMIT_COOLDOWN: retry in ([1-9]\d{0,8}) seconds(?: \((HTTP \d{3}|empty playback response)\))?$',
  ).firstMatch(error);
  if (match == null) return null;
  return (
    delay: Duration(seconds: int.parse(match[1]!)),
    cause: switch (match[2]) {
      'empty playback response' => HongguoBackoff.empty,
      'HTTP 429' => HongguoBackoff.rateLimited,
      null => HongguoBackoff.local,
      _ => HongguoBackoff.retryAfter,
    },
  );
}

Duration? hongguoCooldown(Object error) => hongguoBackoff(error)?.delay;

/// A foreground playback may rotate once after an empty-device response.
/// Explicit HTTP cooldowns, access denials and local-only wait errors never
/// justify registering a replacement installation.
bool shouldRotateHongguoGuest(Object error) {
  if (error is! String) return false;
  final backoff = hongguoBackoff(error);
  if (error.startsWith('RATE_LIMIT_COOLDOWN:')) {
    return backoff?.cause == HongguoBackoff.empty;
  }
  return isHongguoIdentityLimited(error);
}

class HongguoSession {
  HongguoSession(this._store);

  static const _key = 'hongguo.profile.v1';
  final SharedPreferencesAsync _store;
  String? _profile;
  Future<String>? _initializing;
  Future<String>? _rotating;
  Future<void> _writes = Future.value();
  int _generation = 0;

  Future<String> load(Future<String> Function(String saved) initialize) {
    if (_profile case final current?) return Future.value(current);
    final generation = _generation;
    return _initializing ??= _load(initialize, generation).whenComplete(() {
      if (_generation == generation) _initializing = null;
    });
  }

  Future<String> _load(
    Future<String> Function(String saved) initialize,
    int generation,
  ) async {
    await _writes;
    _checkGeneration(generation);
    var saved = '';
    if (generation == 0) {
      try {
        saved = await _store.getString(_key) ?? '';
      } on TypeError {
        // An older or damaged preference can contain a value of another type.
      }
    }
    _checkGeneration(generation);
    final profile = await initialize(saved);
    return _save(profile, previous: saved, generation: generation);
  }

  Future<String> rotate(
    String previous,
    Future<String> Function(String previous) register,
  ) async {
    final current = _profile;
    if (current == null) throw StateError('Guest session reset');
    if (current != previous) return current;
    final generation = _generation;
    return _rotating ??= Future.sync(() => register(current))
        .then(
          (profile) =>
              _save(profile, previous: current, generation: generation),
        )
        .whenComplete(() {
          if (_generation == generation) _rotating = null;
        });
  }

  Future<String> _save(
    String profile, {
    required String previous,
    required int generation,
  }) async {
    _checkGeneration(generation);
    if (profile.isEmpty) throw const FormatException('Empty guest profile');
    if (profile != previous) {
      _writes = _writes
          .then((_) => _store.setString(_key, profile))
          .catchError((Object _) {});
      await _writes;
      _checkGeneration(generation);
    }
    _profile = profile;
    return profile;
  }

  void _checkGeneration(int generation) {
    if (_generation != generation) throw StateError('Guest session reset');
  }

  Future<void> reset() {
    _generation++;
    _profile = null;
    _initializing = null;
    _rotating = null;
    final removal = _writes.then((_) => _store.remove(_key));
    _writes = removal.catchError((Object _) {});
    return removal;
  }
}
