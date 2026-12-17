import 'package:flutter/foundation.dart' show kIsWeb;

import 'src/rust/api/library.dart';
import 'season_identity.dart';

final _hongguoEpisodeId = RegExp(r'^\d{4,30}$');

typedef EpisodeChoice = ({Drama season, int index});

String playbackClock(int ms) {
  final seconds = ms ~/ 1000;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

extension DramaPlayback on Drama {
  Iterable<Episode> get fullEpisodes => episodes.where((e) => e.isFullLength);

  int get onDemandCount =>
      episodes.where((e) => e.needsHongguoAppStream).length;

  Drama forPlayback(
    Map<String, dynamic> renditions, {
    List<Episode> supplemental = const [],
    bool supportsCenc = true,
    bool hongguoSeries = false,
  }) {
    final order = publishedIds ?? [for (final episode in episodes) episode.id];
    final media = {
      for (final e in episodes)
        if ((e.isFullLength || e.isPreview) &&
            e.sha256 != null &&
            (e.bytes ?? 0) > 0)
          e.id: e,
    };
    for (final e in supplemental) {
      if (!order.contains(e.id) ||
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
    final playback = <Episode>[];
    for (final (index, id) in order.indexed) {
      final playable = media[id]
          ?.withPlaybackRenditions(renditions)
          ._playable(supportsCenc);
      if (playable != null) {
        playback.add(
          hongguo && playable.isPreview
              ? playable.withTitle('第${index + 1}集')
              : playable,
        );
      } else if (hongguo && _hongguoEpisodeId.hasMatch(id)) {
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
      episodes: playback,
    );
  }

  int? nextEpisodeIndex(int current) => _adjacentEpisodeIndex(current, 1);

  int? previousEpisodeIndex(int current) => _adjacentEpisodeIndex(current, -1);

  bool endsSeasonAt(int current) {
    final ids = publishedIds;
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
    final index = episodes.indexWhere(
      (e) => e.id == id && (e.isFullLength || e.playsHongguoApp),
    );
    return index < 0 ? null : index;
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
    final position = ids?.indexOf(episodes[current].id) ?? current;
    final adjacent = position + offset;
    if (position < 0 ||
        adjacent < 0 ||
        adjacent >= (ids?.length ?? episodes.length)) {
      return null;
    }
    final next = ids == null
        ? adjacent
        : episodes.indexWhere((e) => e.id == ids[adjacent]);
    return next < 0 ||
            (!episodes[next].isFullLength && !episodes[next].playsHongguoApp)
        ? null
        : next;
  }

  int? startingIndex({String? selectedId, Progress? last}) {
    final index = episodes.indexWhere(
      (e) => e.id == (selectedId ?? last?.episode),
    );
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
