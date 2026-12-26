import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'platform.dart';
import 'release.dart';

enum UpdateStage {
  idle,
  checking,
  current,
  available,
  downloading,
  ready,
  opening,
  opened,
}

class UpdateController extends ChangeNotifier {
  UpdateController(this.platform, {this.current = installedVersion});

  final UpdatePlatform platform;
  final String current;
  UpdateStage _stage = UpdateStage.idle;
  UpdateStage get stage => _stage;
  UpdateTarget get target => platform.target;
  UpdateFailure? _error;
  UpdateFailure? get error => _error;
  Release? _release;
  Release? get release => _release;
  PreparedUpdate? _package;
  http.Client? _active;
  DateTime? _checkedAt;
  DateTime? get checkedAt => _checkedAt;
  DateTime? _attemptedAt;
  double _progress = 0;
  double get progress => _progress;
  bool _disposed = false;
  bool get busy =>
      _stage == UpdateStage.checking ||
      _stage == UpdateStage.downloading ||
      _stage == UpdateStage.opening;

  void _set(UpdateStage stage, [UpdateFailure? failure]) {
    if (_disposed) return;
    _stage = stage;
    _error = failure;
    notifyListeners();
  }

  Future<void> check({bool automatic = false}) async {
    if (_disposed || busy) return;
    final now = DateTime.now();
    if (automatic &&
        (_package != null ||
            (_attemptedAt != null &&
                now.difference(_attemptedAt!) < const Duration(hours: 6)))) {
      return;
    }
    _attemptedAt = now;
    final previous = _stage;
    _set(UpdateStage.checking);
    http.Client? client;
    try {
      client = _active = platform.client();
      final latest = await GitHubReleases(client)
          .fetch(target)
          .timeout(const Duration(seconds: 20));
      if (_disposed) return;
      final newer = versionCode(latest.version) > versionCode(current);
      if (latest.version != _release?.version ||
          latest.asset?.sha256 != _release?.asset?.sha256) {
        if (previous != UpdateStage.opened) unawaited(_package?.discard());
        _package = null;
      }
      _checkedAt = DateTime.now();
      _release = newer ? latest : null;
      _set(
        !newer
            ? UpdateStage.current
            : _package == null
            ? UpdateStage.available
            : UpdateStage.ready,
      );
    } catch (e) {
      _set(previous, _failure(e));
    } finally {
      client?.close();
      if (identical(_active, client)) _active = null;
    }
  }

  Future<void> download() async {
    final asset = _release?.asset;
    if (_disposed || _stage != UpdateStage.available || asset == null) return;
    http.Client? client;
    _progress = 0;
    try {
      client = _active = platform.client();
      _set(UpdateStage.downloading);
      void progress(int received) {
        if (!identical(client, _active)) return;
        final fraction = received / asset.size;
        if (fraction - _progress >= .005 || fraction == 1) {
          _progress = fraction;
          notifyListeners();
        }
      }

      final package = await platform.prepare(
        GitHubReleases(client),
        asset,
        progress,
      );
      if (!identical(client, _active)) {
        await package.discard();
        return;
      }
      _package = package;
      _set(UpdateStage.ready);
    } catch (e) {
      if (identical(client, _active)) _set(UpdateStage.available, _failure(e));
    } finally {
      client?.close();
      if (identical(client, _active)) _active = null;
    }
  }

  void cancel() {
    if (_stage != UpdateStage.downloading) return;
    _active?.close();
    _active = null;
    _set(UpdateStage.available);
  }

  Future<void> install() async {
    if (_disposed || busy) return;
    final package = _package;
    if (package == null &&
        target != UpdateTarget.web &&
        target != UpdateTarget.harmony) {
      return;
    }
    final previous = stage;
    _set(UpdateStage.opening);
    try {
      if (package == null) {
        await platform.refresh();
        _set(previous);
      } else {
        await package.open();
        _set(UpdateStage.opened);
      }
    } catch (e) {
      if (package != null &&
          (e == UpdateFailure.integrity || e == UpdateFailure.signature)) {
        _package = null;
        await package.discard();
        _set(UpdateStage.available, e as UpdateFailure);
      } else {
        _set(
          previous,
          e is UpdateFailure
              ? e
              : package == null
              ? UpdateFailure.deployment
              : UpdateFailure.installer,
        );
      }
    }
  }

  UpdateFailure _failure(Object e) => switch (e) {
    UpdateFailure failure => failure,
    FormatException() => UpdateFailure.invalidRelease,
    _ => UpdateFailure.network,
  };

  @override
  void dispose() {
    _disposed = true;
    _active?.close();
    _active = null;
    if (_stage == UpdateStage.ready) unawaited(_package?.discard());
    super.dispose();
  }
}
