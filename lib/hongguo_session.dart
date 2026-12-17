import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

final hongguoOrigin = Uri.https('api5-normal-sinfonlinea.fqnovel.com', '/');
final hongguoSession = HongguoSession(SharedPreferencesAsync());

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

/// Only the first request needs to establish the guest installation. Once it
/// exists, unrelated reads can run concurrently without rewriting it to disk.
class HongguoSession {
  HongguoSession(this._store);

  static const _key = 'hongguo.profile.v1';
  final SharedPreferencesAsync _store;
  String? _profile;
  Future<void>? _initializing;
  Future<void> _writes = Future.value();
  int _generation = 0;

  Future<T> run<T>(
    Future<T> Function(String profile) request,
    String Function(T) profileOf,
  ) async {
    while (_initializing != null) {
      await _initializing;
    }
    final generation = _generation;
    final first = _profile == null ? Completer<void>() : null;
    if (first != null) _initializing = first.future;
    try {
      if (first != null) {
        await _writes;
        final saved = await _store.getString(_key);
        if (generation != _generation) throw StateError('Guest session reset');
        if (saved != null && saved.isNotEmpty) {
          _profile = saved;
          _initializing = null;
          first.complete();
        }
      }
      final before = _profile;
      final result = await request(before ?? '');
      final after = profileOf(result);
      if (_generation == generation &&
          _profile == before &&
          after != before &&
          after.isNotEmpty) {
        _profile = after;
        _writes = _writes
            .then((_) => _store.setString(_key, after))
            .catchError((Object _) {});
        await _writes;
      }
      return result;
    } finally {
      if (first != null && !first.isCompleted) {
        _initializing = null;
        first.complete();
      }
    }
  }

  Future<void> reset() {
    _generation++;
    _profile = null;
    final removal = _writes.then((_) => _store.remove(_key));
    _writes = removal.catchError((Object _) {});
    return removal;
  }
}
