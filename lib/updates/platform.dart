import 'package:http/http.dart' as http;

import 'release.dart';

export 'platform_native.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    show createUpdatePlatform;

abstract interface class UpdatePlatform {
  UpdateTarget get target;
  http.Client client();
  Future<PreparedUpdate> prepare(
    GitHubReleases source,
    ReleaseAsset asset,
    void Function(int) progress,
  );
  Future<void> refresh();
}

abstract interface class PreparedUpdate {
  Future<void> open();
  Future<void> discard();
}
