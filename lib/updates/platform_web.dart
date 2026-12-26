import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import '../offline_web_worker.dart';
import 'platform.dart';
import 'release.dart';

UpdatePlatform createUpdatePlatform() => _WebUpdates();

class _WebUpdates implements UpdatePlatform {
  @override
  UpdateTarget get target => const bool.fromEnvironment('SABLEEN_HARMONY')
      ? UpdateTarget.harmony
      : UpdateTarget.web;

  @override
  http.Client client() => http.Client();

  @override
  Future<PreparedUpdate> prepare(
    GitHubReleases source,
    ReleaseAsset asset,
    void Function(int) progress,
  ) => throw UnsupportedError('No native package on the Web');

  @override
  Future<void> refresh() async {
    if (target == UpdateTarget.harmony) {
      web.window.location.assign('https://sableen.invalid/appgallery-update');
      return;
    }
    // A GitHub release may precede deployment to this particular site.
    final base = Uri.parse(web.document.baseURI);
    final abort = web.AbortController();
    final timer = Timer(const Duration(seconds: 15), () => abort.abort());
    final Object? info;
    try {
      final response = await web.window
          .fetch(
            base.resolve('version.json').toString().toJS,
            web.RequestInit(
              cache: 'no-store',
              redirect: 'error',
              signal: abort.signal,
            ),
          )
          .toDart;
      if (!response.ok) throw UpdateFailure.deployment;
      info = jsonDecode((await response.text().toDart).toDart);
    } finally {
      timer.cancel();
    }
    if (info is! Map ||
        info['app_name'] != 'sableen' ||
        versionCode('${info['version']}+${info['build_number']}') <=
            versionCode(installedVersion)) {
      throw UpdateFailure.deployment;
    }
    final workers = web.window.navigator.serviceWorker;
    final registration = await workers.getRegistration(base.toString()).toDart;
    final previous = registration?.active;
    if (registration != null && isOfflineWorker(base, previous?.scriptURL)) {
      final filename = info['offline_worker'];
      final web.ServiceWorker? worker;
      if (filename == null) {
        // Support sites still deploying the fixed worker URL.
        await registration.update().toDart.timeout(const Duration(seconds: 30));
        worker =
            registration.installing ??
            registration.waiting ??
            (registration.active != previous ? registration.active : null);
      } else {
        if (filename is! String || !versionedOfflineWorker.hasMatch(filename)) {
          throw UpdateFailure.deployment;
        }
        final script = base.resolve(filename).toString();
        // Register the exact shell named by the site's deployed build.
        final update = await workers
            .register(
              script.toJS,
              web.RegistrationOptions(updateViaCache: 'none'),
            )
            .toDart
            .timeout(const Duration(seconds: 30));
        worker = [
          update.installing,
          update.waiting,
          update.active,
        ].where((candidate) => candidate?.scriptURL == script).firstOrNull;
      }
      if (worker == null) throw UpdateFailure.deployment;
      await _activate(worker);
    }
    web.window.location.reload();
  }

  Future<void> _activate(web.ServiceWorker worker) async {
    final ready = Completer<void>();
    void changed(web.Event? _) {
      if (ready.isCompleted) return;
      if (worker.state == 'installed') {
        worker.postMessage('sableen-activate'.toJS);
      }
      if (worker.state == 'activated' || worker.state == 'redundant') {
        ready.complete();
      }
    }

    final listener = changed.toJS;
    worker.addEventListener('statechange', listener);
    try {
      changed(null);
      await ready.future.timeout(const Duration(minutes: 3));
    } finally {
      worker.removeEventListener('statechange', listener);
    }
    if (worker.state != 'activated') throw UpdateFailure.deployment;
  }
}
