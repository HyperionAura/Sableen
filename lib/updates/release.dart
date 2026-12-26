import 'dart:convert';

import 'package:http/http.dart' as http;

const repository = 'https://github.com/HyperionAura/Sableen';
const _buildName = String.fromEnvironment('FLUTTER_BUILD_NAME');
const _buildNumber = String.fromEnvironment('FLUTTER_BUILD_NUMBER');
const installedVersion = '$_buildName+$_buildNumber';

/// The fourth field is ordered, just like the release workflow and Android's
/// versionCode. SemVer would incorrectly ignore a build-only update.
int versionCode(String version) {
  final match = RegExp(
    r'^(0|[1-9]\d?)\.(0|[1-9]\d?)\.(0|[1-9]\d?)\+([1-9]\d?)$',
  ).firstMatch(version);
  if (match == null || int.parse(match[1]!) > 20) {
    throw const FormatException('Invalid Sableen version');
  }
  return match
      .groups([1, 2, 3, 4])
      .fold(0, (code, part) => code * 100 + int.parse(part!));
}

enum UpdateTarget {
  android('Android', 'Sableen-android-universal.apk'),
  windows('Windows x64', 'Sableen-windows-x64-setup.exe'),
  linux('Ubuntu 24.04 x64', 'Sableen-ubuntu24-amd64.deb'),
  macos('macOS', 'Sableen-macos-universal.zip'),
  harmony('HarmonyOS'),
  web('Web'),
  ios('iOS'),
  other('');

  const UpdateTarget(this.label, [this.filename]);
  final String label;
  final String? filename;
}

enum UpdateFailure implements Exception {
  network,
  rateLimited,
  invalidRelease,
  integrity,
  storage,
  installer,
  signature,
  permission,
  deployment,
}

class ReleaseAsset {
  const ReleaseAsset._(this.url, this.size, this.sha256, this.code);
  final Uri url;
  final int size;
  final String sha256;
  final int code;
  String get name => url.pathSegments.last;
}

class Release {
  const Release._(this.version, this.notes, this.asset);
  final String version;
  final String notes;
  final ReleaseAsset? asset;
  Uri get page =>
      Uri.parse('$repository/releases/tag/v${Uri.encodeComponent(version)}');

  static Release parse(Object? data, UpdateTarget target) {
    if (data is! Map<String, dynamic> ||
        data['draft'] != false ||
        data['prerelease'] != false ||
        data['assets'] is! List ||
        data['tag_name'] is! String) {
      throw const FormatException('Expected a stable release');
    }
    final tag = data['tag_name'] as String;
    if (!tag.startsWith('v')) throw const FormatException('Missing tag prefix');
    final version = tag.substring(1);
    final code = versionCode(version);
    final name = target.filename;
    ReleaseAsset? asset;
    for (final entry in data['assets'] as List) {
      if (name == null || entry is! Map || entry['name'] != name) continue;
      final size = entry['size'];
      final digest = entry['digest'];
      final url = Uri.parse(
        '$repository/releases/download/${Uri.encodeComponent(tag)}/$name',
      );
      if (asset != null ||
          entry['state'] != 'uploaded' ||
          entry['browser_download_url'] != url.toString() ||
          size is! int ||
          size <= 0 ||
          size >= 2 << 30 ||
          digest is! String ||
          !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest)) {
        throw const FormatException('Untrusted release asset');
      }
      asset = ReleaseAsset._(url, size, digest.substring(7), code);
    }
    final body = data['body'];
    return Release._(version, body is String ? body.trim() : '', asset);
  }
}

class GitHubReleases {
  GitHubReleases(this.client);
  final http.Client client;
  static final latest = Uri.https(
    'api.github.com',
    '/repos/HyperionAura/Sableen/releases/latest',
  );

  Future<Release> fetch(UpdateTarget target) async {
    final request = http.Request('GET', latest)..followRedirects = false;
    request.headers['Accept'] = 'application/vnd.github+json';
    final response = await client.send(request);
    if (response.statusCode == 429 || response.statusCode == 403) {
      throw UpdateFailure.rateLimited;
    }
    if (response.statusCode != 200) throw UpdateFailure.network;
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 512 * 1024) {
        throw UpdateFailure.invalidRelease;
      }
      bytes.addAll(chunk);
    }
    return Release.parse(jsonDecode(utf8.decode(bytes)), target);
  }

  Future<http.StreamedResponse> download(ReleaseAsset asset) async {
    var url = asset.url;
    for (var hop = 0; hop < 4; hop++) {
      final request = http.Request('GET', url)..followRedirects = false;
      request.headers['Accept-Encoding'] = 'identity';
      final response = await client.send(request);
      if (response.statusCode == 200) {
        if (response.contentLength != null &&
            response.contentLength != asset.size) {
          throw UpdateFailure.integrity;
        }
        return response;
      }
      final location = response.headers['location'];
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) ||
          location == null) {
        throw UpdateFailure.network;
      }
      await response.stream.listen(null).cancel();
      url = Uri.parse(location);
      if (url.scheme != 'https' ||
          url.port != 443 ||
          url.userInfo.isNotEmpty ||
          url.hasFragment ||
          !const {
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(url.host)) {
        throw UpdateFailure.invalidRelease;
      }
    }
    throw UpdateFailure.invalidRelease;
  }
}
