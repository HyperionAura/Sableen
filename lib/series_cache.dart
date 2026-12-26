import 'dart:convert';

import 'src/rust/api/library.dart';

/// Persistent cache for episode lists loaded from Hongguo website or App detail.
///
/// Only public metadata and playback URLs are stored. The anonymous device
/// profile and license material stay in their dedicated stores. Records are
/// validated on read so a truncated or manually edited preference value can
/// never crash the library.
const seriesCacheKey = 'series.v1.hydrated';
const _version = 1;
const maxCachedSeries = 12;
const _maxEpisodes = 4000;
const _maxListedIds = 20000;
const _maxEncodings = 16;
const _maxEncodedLength = 8 << 20;

class CachedSeries {
  const CachedSeries({
    required this.drama,
    required this.savedAt,
    this.comic = false,
  });

  final Drama drama;
  final bool comic;

  /// Seconds since the Unix epoch, used to keep the most recently opened
  /// series when the cache is pruned.
  final int savedAt;
}

String encodeSeriesCache(
  Iterable<CachedSeries> series, {
  int maxEntries = maxCachedSeries,
}) {
  final entries = series.toList(growable: false)
    ..sort((a, b) => b.savedAt.compareTo(a.savedAt));
  // Let the encoder visit each episode lazily. Building an intermediate map
  // for every episode at once duplicates the whole catalog on each write.
  return jsonEncode({
    'version': _version,
    'series': [
      for (final entry in entries.take(maxEntries))
        {
          'savedAt': entry.savedAt,
          'comic': entry.comic,
          'drama': _encodeDrama(entry.drama),
        },
    ],
  }, toEncodable: (value) => _encodeEpisode(value as Episode));
}

List<CachedSeries> decodeSeriesCache(
  String source, {
  int maxEntries = maxCachedSeries,
}) {
  if (source.length > _maxEncodedLength) {
    throw const FormatException('Series cache is too large');
  }
  final root = jsonDecode(source);
  if (root is! Map<String, dynamic>) {
    throw const FormatException('Invalid series cache');
  }
  if (root['version'] != _version) {
    throw const FormatException('Unsupported series cache version');
  }
  final records = root['series'];
  if (records is! List || records.length > maxEntries) {
    throw const FormatException('Invalid series cache entries');
  }
  final result = <CachedSeries>[];
  final seen = <String>{};
  for (final record in records) {
    try {
      if (record is! Map<String, dynamic>) {
        throw const FormatException('Invalid series cache entry');
      }
      // Legacy entries predate savedAt and may contain stale playback URLs.
      // Keep their episode IDs for history but resolve media from the current
      // catalog until the title is hydrated again.
      final legacy = record['savedAt'] == null;
      final drama = _decodeDrama(record['drama'], legacy: legacy);
      if (!seen.add(drama.id)) continue;
      result.add(
        CachedSeries(
          drama: drama,
          comic: record['comic'] == true,
          savedAt: legacy
              ? 0
              : _integer(record['savedAt'], min: 0, max: 1 << 62),
        ),
      );
    } on FormatException {
      // One bad record must not discard the rest of the cache.
    }
  }
  return result;
}

Map<String, dynamic> _encodeDrama(Drama drama) => {
  'id': drama.id,
  'title': drama.title,
  'tags': drama.tags,
  'cover': drama.cover,
  'seriesGroup': drama.seriesGroup,
  'seasonNumber': drama.seasonNumber,
  'episodeCount': drama.episodeCount,
  'publishedIds': drama.publishedIds,
  'episodes': drama.episodes,
};

Map<String, dynamic> _encodeEpisode(Episode episode) => {
  'id': episode.id,
  'title': episode.title,
  if (episode.url.isNotEmpty) 'url': episode.url,
  'clearKeyUrl': ?episode.clearKeyUrl,
  'page': ?episode.page,
  'bytes': ?episode.bytes,
  'sha256': ?episode.sha256,
  'mirrors': ?episode.mirrors,
  // Keep the v1 array for compatibility with existing installations.
  'encodings': episode.encodings == null
      ? const []
      : [
          for (final file in episode.encodings ?? const <VideoEncoding>[])
            {
              'width': file.width,
              'height': file.height,
              'url': file.url,
              'bytes': file.bytes,
              'sha256': file.sha256,
              'clearKeyUrl': file.clearKeyUrl,
            },
        ],
  'durationMs': ?episode.durationMs,
  'listedMs': ?episode.listedMs,
};

Drama _decodeDrama(Object? source, {required bool legacy}) {
  if (source is! Map<String, dynamic>) {
    throw const FormatException('Invalid cached drama');
  }
  final episodes = source['episodes'];
  if (!legacy && (episodes is! List || episodes.length > _maxEpisodes)) {
    throw const FormatException('Invalid cached episode list');
  }
  final published = source['publishedIds'];
  final ids = published == null
      ? null
      : _stringList(published, maxItems: _maxListedIds);
  final drama = Drama(
    id: _identifier(source['id']),
    title: _text(source['title'], max: 400),
    tags: _stringList(source['tags'], maxItems: 32, maxLength: 64),
    cover: _optionalText(source['cover'], max: 4096),
    seriesGroup: _optionalText(source['seriesGroup'], max: 64),
    seasonNumber: _optionalInteger(source['seasonNumber'], min: 0, max: 10000),
    episodeCount: _optionalInteger(source['episodeCount'], min: 0, max: 100000),
    publishedIds: ids,
    episodes: legacy
        ? const []
        : [for (final episode in episodes as List) _decodeEpisode(episode)],
  );
  if (drama.title.isEmpty) {
    throw const FormatException('Incomplete cached drama');
  }
  return drama;
}

Episode _decodeEpisode(Object? source) {
  if (source is! Map<String, dynamic>) {
    throw const FormatException('Invalid cached episode');
  }
  final encodings = source['encodings'];
  if (encodings is! List || encodings.length > _maxEncodings) {
    throw const FormatException('Invalid cached encodings');
  }
  final mirrors = source['mirrors'];
  return Episode(
    id: _identifier(source['id']),
    title: _text(source['title'], max: 400),
    url: _text(source['url'] ?? '', max: 8192),
    clearKeyUrl: _optionalText(source['clearKeyUrl'], max: 8192),
    page: _optionalText(source['page'], max: 8192),
    bytes: _optionalInteger(source['bytes'], min: 0, max: 1 << 50),
    sha256: _optionalText(source['sha256'], max: 128),
    mirrors: mirrors == null
        ? null
        : _stringList(mirrors, maxItems: 16, maxLength: 8192),
    encodings: encodings.isEmpty
        ? const []
        : [for (final file in encodings) _decodeEncoding(file)],
    durationMs: _optionalInteger(source['durationMs'], min: 0, max: 1 << 40),
    listedMs: _optionalInteger(source['listedMs'], min: 0, max: 1 << 40),
  );
}

VideoEncoding _decodeEncoding(Object? source) {
  if (source is! Map<String, dynamic>) {
    throw const FormatException('Invalid cached encoding');
  }
  return VideoEncoding(
    width: _integer(source['width'], min: 0, max: 100000),
    height: _integer(source['height'], min: 0, max: 100000),
    url: _text(source['url'], max: 8192),
    bytes: _integer(source['bytes'], min: 0, max: 1 << 50),
    sha256: _text(source['sha256'], max: 128),
    clearKeyUrl: _optionalText(source['clearKeyUrl'], max: 8192),
  );
}

String _identifier(Object? value) {
  final id = _text(value, max: 64);
  if (id.isEmpty || id.codeUnits.any((unit) => unit < 0x20)) {
    throw const FormatException('Invalid identifier');
  }
  return id;
}

String _text(Object? value, {required int max}) {
  if (value is! String || value.length > max) {
    throw const FormatException('Invalid text');
  }
  return value;
}

String? _optionalText(Object? value, {required int max}) =>
    value == null ? null : _text(value, max: max);

int _integer(Object? value, {required int min, required int max}) {
  if (value is! int || value < min || value > max) {
    throw const FormatException('Invalid integer');
  }
  return value;
}

int? _optionalInteger(Object? value, {required int min, required int max}) =>
    value == null ? null : _integer(value, min: min, max: max);

List<String> _stringList(
  Object? value, {
  required int maxItems,
  int maxLength = 4096,
}) {
  if (value is! List || value.length > maxItems) {
    throw const FormatException('Invalid string list');
  }
  return [for (final item in value) _text(item, max: maxLength)];
}
