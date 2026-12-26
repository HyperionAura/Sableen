import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;

import 'src/rust/api/library.dart';
import 'season_identity.dart';

final _hongguoEpisodeId = RegExp(r'^\d{4,30}$');

typedef EpisodeChoice = ({Drama season, int index});
typedef HongguoPublication = ({String seriesId, int number});
typedef EpisodeCoverage = ({
  int full,
  int demand,
  int? previewMs,
  bool hasMedia,
});
final _coverage = Expando<EpisodeCoverage>();

int _positionOf(List<String> ids, String id, int? hint) {
  if (hint != null && hint >= 0 && hint < ids.length && ids[hint] == id) {
    return hint;
  }
  return ids.indexOf(id);
}

// The bundled publication list already owns every ID in release order. Only
// keep the exceptions (real files and previews), not thousands of empty URLs.
class _PublishedEpisodes extends ListBase<Episode> {
  _PublishedEpisodes(this.ids, this.files);
  final List<String> ids;
  final Map<int, Episode> files;
  // Reuse the hot playback window without retaining an entire season after a
  // scan. Check the position too, since the same ID can have a different title.
  late final _recent = List<(int, Episode)?>.filled(8, null);

  @override
  int get length => ids.length;
  @override
  set length(int value) => throw UnsupportedError('Read-only episode list');
  @override
  void operator []=(int index, Episode value) =>
      throw UnsupportedError('Read-only episode list');
  @override
  Episode operator [](int index) {
    if (files[index] case final file?) return file;
    final slot = index % _recent.length;
    final cached = _recent[slot];
    if (cached != null && cached.$1 == index) return cached.$2;
    final episode = Episode(id: ids[index], title: '第${index + 1}集', url: '');
    _recent[slot] = (index, episode);
    return episode;
  }
}

String playbackClock(int ms) {
  final seconds = ms ~/ 1000;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

extension DramaPlayback on Drama {
  /// Skips synthetic on-demand entries when enumerating stored media.
  Iterable<Episode> get catalogFiles => switch (episodes) {
    _PublishedEpisodes(:final files) => files.values,
    _ => episodes,
  };

  Iterable<Episode> get fullEpisodes =>
      catalogFiles.where((e) => e.isFullLength);

  EpisodeCoverage get coverage => _coverage[this] ??= _countEpisodes();

  EpisodeCoverage _countEpisodes() {
    final files = catalogFiles;
    var full = 0, demand = episodes.length - files.length;
    var hasMedia = false;
    int? previewMs;
    for (final episode in files) {
      if (episode.isFullLength) full++;
      if (episode.needsHongguoAppStream) demand++;
      if (episode.isPreview) previewMs ??= episode.durationMs;
      if (episode.url.isNotEmpty &&
          (episode.isFullLength || episode.isPreview)) {
        hasMedia = true;
      }
    }
    return (
      full: full,
      demand: demand,
      previewMs: previewMs,
      hasMedia: hasMedia,
    );
  }

  int episodeIndex(String id, {int? hint}) {
    if (episodes case _PublishedEpisodes(:final ids)) {
      return _positionOf(ids, id, hint);
    }
    if (hint != null &&
        hint >= 0 &&
        hint < episodes.length &&
        episodes[hint].id == id) {
      return hint;
    }
    return episodes.indexWhere((episode) => episode.id == id);
  }

  int releaseIndex(int index) {
    final ids = publishedIds;
    if (ids == null) return index;
    if (episodes case _PublishedEpisodes list when identical(ids, list.ids)) {
      return index;
    }
    return _positionOf(ids, episodes[index].id, index);
  }

  int? selectableIndex(String id, {required int hint}) {
    final index = episodeIndex(id, hint: hint);
    if (index < 0) return null;
    final file = episodes[index];
    return file.needsHongguoAppStream ||
            file.url.isNotEmpty && (file.isFullLength || file.isPreview)
        ? index
        : null;
  }

  Progress? latestPlayable(Iterable<Progress> history) {
    // Index the bounded history, never a potentially much longer season.
    final matches = <String, (int, Progress)>{};
    for (final entry in history) {
      if (entry.drama == id) matches[entry.episode] ??= (matches.length, entry);
    }
    if (matches.isEmpty) return null;
    final files = episodes;
    final ids = files is _PublishedEpisodes ? files.ids : null;
    (int, Progress)? best;
    for (var i = 0; i < files.length; i++) {
      final match = matches[ids?[i] ?? files[i].id];
      if (match == null || best != null && match.$1 >= best.$1) continue;
      final file = files[i];
      if (!file.isFullLength && !file.playsHongguoApp) continue;
      if (match.$1 == 0) return match.$2;
      best = match;
    }
    return best?.$2;
  }

  Uri? get hongguoDetails => _hongguoEpisodeId.hasMatch(id)
      ? Uri.https('hongguoduanju.com', '/detail', {'series_id': id})
      : null;

  HongguoPublication? publicationOf(Episode file, {int? hint}) {
    if (!file.needsHongguoAppStream || !_hongguoEpisodeId.hasMatch(id)) {
      return null;
    }
    final ids = publishedIds;
    if (ids == null) return null;
    final position = _positionOf(ids, file.id, hint);
    return position < 0 ? null : (seriesId: id, number: position + 1);
  }

  int? get firstHongguoPublicVideo {
    for (final file in catalogFiles) {
      if (file.hasHongguoPublicVideo) return episodeIndex(file.id);
    }
    return null;
  }

  int get onDemandCount => coverage.demand;

  Drama forPlayback(
    Map<String, dynamic> renditions, {
    List<Episode> supplemental = const [],
    bool supportsCenc = true,
    bool hongguoSeries = false,
  }) {
    final order = publishedIds ?? [for (final episode in episodes) episode.id];
    final media = {
      for (final e in catalogFiles)
        if ((e.isFullLength || e.isPreview) &&
            e.sha256 != null &&
            (e.bytes ?? 0) > 0)
          e.id: e,
    };
    final listed = supplemental.isEmpty ? const <String>{} : order.toSet();
    for (final e in supplemental) {
      if (!listed.contains(e.id) ||
          !e.isFullLength ||
          e.sha256 == null ||
          (e.bytes ?? 0) <= 0) {
        throw const FormatException('Invalid supplemental episode');
      }
      if (media[e.id]?.isFullLength != true) media[e.id] = e;
    }
    final hongguo =
        !kIsWeb &&
        supportsCenc &&
        (hongguoSeries || episodes.any((e) => e.playsHongguoApp));
    final sparse =
        hongguo &&
        order.length > media.length &&
        order.every(_hongguoEpisodeId.hasMatch);
    final stored = <int, Episode>{};
    final playback = <Episode>[];
    for (final (index, id) in order.indexed) {
      final playable = media[id]
          ?.withPlaybackRenditions(renditions)
          ._playable(supportsCenc);
      if (playable != null) {
        final file = hongguo && playable.isPreview
            ? playable.withTitle('第${index + 1}集')
            : playable;
        if (sparse) {
          stored[index] = file;
        } else {
          playback.add(file);
        }
      } else if (!sparse && hongguo && _hongguoEpisodeId.hasMatch(id)) {
        playback.add(Episode(id: id, title: '第${index + 1}集', url: ''));
      }
    }
    return Drama(
      id: id,
      title: title,
      tags: tags,
      cover: cover,
      seriesGroup: seriesGroup,
      seasonNumber: seasonNumber,
      episodeCount: episodeCount,
      publishedIds: order,
      episodes: sparse ? _PublishedEpisodes(order, stored) : playback,
    );
  }

  int? nextEpisodeIndex(int current) => _adjacentEpisodeIndex(current, 1);

  int? previousEpisodeIndex(int current) => _adjacentEpisodeIndex(current, -1);

  bool endsSeasonAt(int current) {
    final ids = publishedIds;
    if (ids != null && (episodeCount ?? 0) > ids.length) return false;
    return ids == null
        ? current == episodes.length - 1
        : ids.lastOrNull == episodes[current].id;
  }

  bool startsSeasonAt(int current) => publishedIds == null
      ? current == 0
      : publishedIds!.firstOrNull == episodes[current].id;

  int? boundaryEpisode({required bool first}) {
    final order = publishedIds;
    final id = order == null
        ? (first ? episodes.firstOrNull : episodes.lastOrNull)?.id
        : first
        ? order.firstOrNull
        : order.lastOrNull;
    if (id == null) return null;
    final index = episodeIndex(id, hint: first ? 0 : episodes.length - 1);
    if (index < 0) return null;
    final file = episodes[index];
    return file.isFullLength || file.playsHongguoApp ? index : null;
  }

  int? adjacentSeasonEpisode(Drama adjacent, int offset) {
    if (!sharesSeries(adjacent) ||
        adjacent.seasonIdentity.number != seasonIdentity.number + offset) {
      return null;
    }
    return adjacent.boundaryEpisode(first: offset > 0);
  }

  int? _adjacentEpisodeIndex(int current, int offset) {
    final ids = publishedIds;
    final position = releaseIndex(current);
    final adjacent = position + offset;
    if (position < 0 ||
        adjacent < 0 ||
        adjacent >= (ids?.length ?? episodes.length)) {
      return null;
    }
    final next = ids == null
        ? adjacent
        : episodeIndex(ids[adjacent], hint: current + offset);
    if (next < 0) return null;
    final file = episodes[next];
    return file.isFullLength || file.playsHongguoApp ? next : null;
  }

  int? startingIndex({String? selectedId, Progress? last}) {
    final target = selectedId ?? last?.episode;
    final index = target == null ? -1 : episodeIndex(target);
    if (index >= 0 && selectedId != null && episodes[index].isPreview) {
      return index;
    }
    if (index >= 0 &&
        (episodes[index].isFullLength || episodes[index].playsHongguoApp)) {
      if (selectedId == null &&
          last != null &&
          last.completed &&
          !episodes[index].replacesShorterCut(last)) {
        return nextEpisodeIndex(index) ?? index;
      }
      return index;
    }
    if (selectedId != null) return null;
    final firstPlayable = episodes.indexWhere(
      (e) => e.isFullLength || e.playsHongguoApp,
    );
    return firstPlayable >= 0 ? firstPlayable : null;
  }
}

extension EpisodeMedia on Episode {
  bool get isPreview =>
      page != null &&
      (durationMs ?? 0) > 0 &&
      (listedMs ?? 0) > durationMs! + 1000 &&
      sha256 != null &&
      (bytes ?? 0) > 0;

  // A catalogued preview URL can start serving the published full cut.
  bool get hasHongguoPublicVideo {
    if (!isPreview || clearKeyUrl != null) return false;
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.isScheme('https') &&
        uri.host == 'hongguoduanju.com' &&
        uri.userInfo.isEmpty &&
        !uri.hasPort &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        _publicHongguoPath.hasMatch(uri.path);
  }

  static final _publicHongguoPath = RegExp(
    r'^/video/public/v1_[\w-]{8,128}/360p\.mp4$',
  );

  bool isPublishedCut(int duration, {int? publishedMs}) {
    final published = publishedMs ?? listedMs;
    if (published == null || published <= 0 || duration <= 0) return false;
    final tolerance = math.max(1000, math.min(5000, published ~/ 20));
    return duration >= published - tolerance;
  }

  bool matchesRecordedDuration(int duration) =>
      duration > 0 &&
      durationMs != null &&
      (duration - durationMs!).abs() <= 1000;

  /// True when this episode belongs to a Hongguo player page or has no public
  /// media file. Being on a Hongguo page does not by itself require the
  /// anonymous app path: a verified full MP4 or an offline copy stays public.
  bool get playsHongguoApp {
    if (kIsWeb) return false;
    final page = this.page;
    if (page != null) {
      final uri = Uri.tryParse(page);
      return uri != null &&
          uri.scheme == 'https' &&
          uri.host == 'hongguoduanju.com' &&
          uri.path.startsWith('/player/');
    }
    return url.isEmpty && _hongguoEpisodeId.hasMatch(id);
  }

  /// True only when the anonymous app stream is the right source: a
  /// synthesized entry has no URL, and a catalog preview must not replace the
  /// full episode the app can return.
  bool get needsHongguoAppStream =>
      !kIsWeb && playsHongguoApp && (url.isEmpty || isPreview);

  bool get isFullLength =>
      listedMs != null &&
      listedMs! > 0 &&
      durationMs != null &&
      durationMs! > 0 &&
      (durationMs! - listedMs!).abs() <= 1000;

  bool replacesShorterCut(Progress prior, {bool localFile = false}) =>
      prior.episode == id &&
      prior.durationMs > 0 &&
      (isFullLength && prior.durationMs + 1000 < durationMs! ||
          playsHongguoApp &&
              !localFile &&
              isPreview &&
              (prior.durationMs - durationMs!).abs() <= 1000);

  bool hasLongerHistory(Progress prior, {bool localFile = false}) =>
      isPreview &&
      (localFile || !playsHongguoApp) &&
      prior.episode == id &&
      prior.durationMs > durationMs! + 1000;

  Episode? _playable(bool supportsCenc) {
    final files = encodings ?? const <VideoEncoding>[];
    if (supportsCenc ||
        clearKeyUrl == null && files.every((f) => f.clearKeyUrl == null)) {
      return this;
    }
    final clear = files
        .where((f) => f.clearKeyUrl == null)
        .toList(growable: false);
    if (clear.isEmpty) return null;
    final selected =
        clear.where((f) => f.sha256 == sha256).firstOrNull ?? clear.first;
    return withEncoding(selected, available: clear);
  }

  Episode withTitle(String value) => Episode(
    id: id,
    title: value,
    url: url,
    clearKeyUrl: clearKeyUrl,
    page: page,
    bytes: bytes,
    sha256: sha256,
    mirrors: mirrors,
    encodings: encodings,
    durationMs: durationMs,
    listedMs: listedMs,
  );

  Episode withEncoding(VideoEncoding file, {List<VideoEncoding>? available}) =>
      Episode(
        id: id,
        title: title,
        url: file.url,
        clearKeyUrl: file.clearKeyUrl,
        page: page,
        bytes: file.bytes,
        sha256: file.sha256,
        durationMs: durationMs,
        listedMs: listedMs,
        encodings: available ?? encodings,
        mirrors: file.sha256 == sha256 ? mirrors : null,
      );

  Episode withPlaybackRenditions(Map<String, dynamic> renditions) {
    final primary = renditions[sha256];
    if (primary == null &&
        !(encodings?.any((f) => renditions.containsKey(f.sha256)) ?? false)) {
      return this;
    }
    ({String url, String hash, int bytes}) asset(dynamic record) {
      if (record case {'sha256': final String hash, 'bytes': final int bytes}
          when RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) && bytes > 0) {
        return (
          url: 'asset:///assets/renditions/$hash.mp4',
          hash: hash,
          bytes: bytes,
        );
      }
      throw const FormatException('Invalid playback rendition');
    }

    final main = primary == null ? null : asset(primary);
    return Episode(
      id: id,
      title: title,
      page: page,
      durationMs: durationMs,
      listedMs: listedMs,
      url: main?.url ?? url,
      clearKeyUrl: main == null ? clearKeyUrl : null,
      sha256: main?.hash ?? sha256,
      bytes: main?.bytes ?? bytes,
      mirrors: main == null ? mirrors : null,
      encodings: encodings
          ?.map((f) {
            final record = renditions[f.sha256];
            if (record == null) return f;
            final converted = asset(record);
            return VideoEncoding(
              width: f.width,
              height: f.height,
              url: converted.url,
              bytes: converted.bytes,
              sha256: converted.hash,
            );
          })
          .toList(growable: false),
    );
  }

  Iterable<Episode> get files sync* {
    yield this;
    for (final file in encodings ?? const <VideoEncoding>[]) {
      if (file.sha256 != sha256) yield withEncoding(file);
    }
  }
}
