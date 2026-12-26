import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../system_proxy.dart';
import 'platform.dart';
import 'release.dart';

UpdatePlatform createUpdatePlatform() => NativeUpdates();

class _SystemClient extends http.BaseClient {
  final _connections = <IOClient>[];
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final route = await systemMediaRoute(request.url);
    if (_closed) throw http.ClientException('Update cancelled');
    final client = IOClient(
      HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..userAgent = 'Sableen/$installedVersion'
        ..findProxy = (_) => route,
    );
    _connections.add(client);
    return client.send(request);
  }

  @override
  void close() {
    _closed = true;
    for (final client in _connections) {
      client.close();
    }
    _connections.clear();
  }
}

class NativeUpdates implements UpdatePlatform {
  NativeUpdates({this.directory = getApplicationCacheDirectory});
  final Future<Directory> Function() directory;

  @override
  UpdateTarget get target {
    if (Platform.isAndroid) return UpdateTarget.android;
    if (Platform.isIOS) return UpdateTarget.ios;
    if (Platform.isMacOS) return UpdateTarget.macos;
    if (Abi.current() == Abi.windowsX64) return UpdateTarget.windows;
    if (Abi.current() == Abi.linuxX64) return UpdateTarget.linux;
    return UpdateTarget.other;
  }

  @override
  http.Client client() => _SystemClient();

  @override
  Future<void> refresh() =>
      throw UnsupportedError('Native updates require an asset');

  @override
  Future<PreparedUpdate> prepare(
    GitHubReleases source,
    ReleaseAsset asset,
    void Function(int) progress,
  ) async {
    Directory? work;
    var complete = false;
    try {
      final root = await Directory('${(await directory()).path}/updates')
          .create(recursive: true);
      await _prune(root);
      work = await root.createTemp('release-');
      final part = File('${work.path}/download.part');
      final response = await source
          .download(asset)
          .timeout(const Duration(seconds: 60));
      var received = 0;
      final file = await part.open(mode: FileMode.writeOnly);
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 30),
        )) {
          received += chunk.length;
          if (received > asset.size) throw UpdateFailure.integrity;
          await file.writeFrom(chunk);
          progress(received);
        }
        await file.flush();
      } finally {
        await file.close();
      }
      await _verify(part, asset);
      final package = await part.rename('${work.path}/${asset.name}');
      if (Platform.isWindows) {
        // Preserve the Internet zone for Windows attachment security checks.
        await File('${package.path}:Zone.Identifier').writeAsString(
          '[ZoneTransfer]\r\nZoneId=3\r\nHostUrl=${asset.url}\r\n',
          flush: true,
        );
      }
      complete = true;
      return _Package(package, asset);
    } on FileSystemException {
      throw UpdateFailure.storage;
    } finally {
      if (!complete && work != null) await _remove(work);
    }
  }

  Future<void> _prune(Directory root) async {
    final cutoff = DateTime.now().subtract(const Duration(days: 1));
    await for (final entry in root.list(followLinks: false)) {
      if (entry is Directory &&
          entry.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('release-') &&
          (await entry.stat()).modified.isBefore(cutoff)) {
        await _remove(entry);
      }
    }
  }
}

Future<void> _remove(Directory work) async {
  try {
    await work.delete(recursive: true);
  } on FileSystemException {
    // A running installer may still hold a file. Retry on the next download.
  }
}

Future<void> _verify(File file, ReleaseAsset asset) async {
  // A universal APK can exceed 140 MiB. Keep hashing off the rendering isolate.
  final valid = await Isolate.run(() => _matches(file, asset));
  if (!valid) throw UpdateFailure.integrity;
}

class _HashSink implements Sink<Digest> {
  Digest? result;

  @override
  void add(Digest data) => result = data;

  @override
  void close() {}
}

bool _matches(File file, ReleaseAsset asset) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  final input = file.openSync();
  try {
    if (input.lengthSync() != asset.size) return false;
    final result = _HashSink();
    final hash = sha256.startChunkedConversion(result);
    final buffer = Uint8List(128 * 1024);
    var remaining = asset.size;
    while (remaining > 0) {
      final count = input.readIntoSync(buffer);
      if (count <= 0 || count > remaining) return false;
      hash.add(Uint8List.sublistView(buffer, 0, count));
      remaining -= count;
    }
    hash.close();
    return input.lengthSync() == asset.size &&
        result.result?.toString() == asset.sha256;
  } finally {
    input.closeSync();
  }
}

class _Package implements PreparedUpdate {
  _Package(this.file, this.asset);
  final File file;
  final ReleaseAsset asset;

  @override
  Future<void> discard() => _remove(file.parent);

  @override
  Future<void> open() async {
    await _verify(file, asset);
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('sableen/updates').invokeMethod<void>(
          'install',
          {'path': file.path, 'versionCode': asset.code},
        );
      } on PlatformException catch (error) {
        throw switch (error.code) {
          'signature' => UpdateFailure.signature,
          'permission' => UpdateFailure.permission,
          _ => UpdateFailure.installer,
        };
      }
    } else if (Platform.isMacOS) {
      // Keep Gatekeeper and Archive Utility in control of the notarized ZIP.
      final result = await Process.run('/usr/bin/open', ['-R', file.path]);
      if (result.exitCode != 0) throw UpdateFailure.installer;
    } else if (!await launchUrl(
      file.uri,
      mode: LaunchMode.externalApplication,
    )) {
      throw UpdateFailure.installer;
    }
  }
}
