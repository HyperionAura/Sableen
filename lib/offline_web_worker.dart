final versionedOfflineWorker = RegExp(r'^sableen-offline-[a-f0-9]{64}\.js$');

bool isOfflineWorker(Uri base, String? scriptUrl) {
  if (scriptUrl == null) return false;
  final script = Uri.parse(scriptUrl);
  if (script.pathSegments.isEmpty) return false;
  final filename = script.pathSegments.last;
  return (filename == 'sableen-offline.js' ||
          versionedOfflineWorker.hasMatch(filename)) &&
      script == base.resolve(filename);
}
