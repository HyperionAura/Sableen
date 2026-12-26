import 'dart:convert';
import 'dart:isolate';

import 'playback_source.dart';
import 'publisher_stream.dart';
import 'src/rust/api/library.dart';

final hongguoPublicPages = HongguoPublicPages();

typedef _Page = ({
  Map<String, String> targets,
  String current,
  int? number,
  int? count,
  PlaybackSource? video,
});

/// The website publishes an episode map and, on some pages, a public MP4.
/// An entry in the map alone is never evidence that a file is available.
class HongguoPublicPages {
  HongguoPublicPages({this.read = _read});

  final Future<String> Function(Uri, String) read;
  final _pages = <Uri, ({Stopwatch age, Future<_Page?> page})>{};
  static final _id = RegExp(r'^\d{4,30}$');
  static final _alias = RegExp(r'^v1_[\w-]{8,128}$');
  static const _host = 'hongguoduanju.com';
  static const _timeout = Duration(seconds: 4);

  void clear() => _pages.clear();

  /// A public premiere can be watched without a complete episode list. Keep
  /// this temporary selection out of the series cache and never use it to
  /// replace a different episode from history.
  Future<Drama?> premiere(
    Drama title,
    Future<String> Function(Uri) route, {
    String? resumeId,
  }) async {
    if (!_id.hasMatch(title.id) || title.episodes.isNotEmpty) return null;
    final page = await _page(
      Uri.https(_host, '/player/${title.id}'),
      title.id,
      route,
    );
    if (page == null ||
        page.video == null ||
        page.number != 1 ||
        page.count == null) {
      return null;
    }
    final id = page.targets.entries
        .where((entry) => entry.value == page.current)
        .singleOrNull
        ?.key;
    if (id == null ||
        resumeId != null && resumeId != id ||
        title.publishedIds?.isNotEmpty == true &&
            title.publishedIds!.first != id) {
      return null;
    }
    return Drama(
      id: title.id,
      title: title.title,
      tags: title.tags,
      cover: title.cover,
      seriesGroup: title.seriesGroup,
      seasonNumber: title.seasonNumber,
      episodeCount: page.count,
      publishedIds: [id],
      episodes: [Episode(id: id, title: '第1集', url: '')],
    );
  }

  static Future<String> _read(Uri uri, String proxy) => readPublisherText(
    uri,
    proxy,
    'text/html',
    1 << 20,
    timeout: _timeout,
    retry: false,
  );

  Future<PlaybackSource?> find(
    String episodeId,
    PlaybackRequest request,
    Future<String> Function(Uri) route,
  ) async {
    final publication = request.publication;
    if (request.exact ||
        publication == null ||
        !_id.hasMatch(publication.seriesId) ||
        !_id.hasMatch(episodeId)) {
      return null;
    }
    request.checkActive();
    final series = publication.seriesId;
    final base = Uri.https(_host, '/player/$series');
    var page = await _page(base, series, route);
    request.checkActive();
    final target = page?.targets[episodeId];
    if (target == null) return null;
    if (page!.current != target) {
      page = await _page(
        Uri.https(_host, '/player/$series/$target'),
        series,
        route,
      );
      request.checkActive();
    }
    if (page == null ||
        page.current != target ||
        page.targets[episodeId] != target ||
        page.number != publication.number) {
      return null;
    }
    if (!request.prefetch && !request.warmup) {
      request.onEpisodePage?.call(Uri.https(_host, '/player/$series/$target'));
    }
    return page.video;
  }

  Future<_Page?> _page(
    Uri uri,
    String series,
    Future<String> Function(Uri) route,
  ) {
    _pages.removeWhere(
      (_, entry) => entry.age.elapsed >= const Duration(minutes: 3),
    );
    final cached = _pages[uri];
    if (cached != null) return cached.page;
    if (_pages.length >= 24) _pages.remove(_pages.keys.first);
    final age = Stopwatch()..start();
    final page = _load(uri, series, route, age);
    _pages[uri] = (age: age, page: page);
    return page;
  }

  Future<_Page?> _load(
    Uri uri,
    String series,
    Future<String> Function(Uri) route,
    Stopwatch age,
  ) async {
    try {
      final proxy = await Future.sync(() => route(uri)).timeout(_timeout);
      final text = await read(uri, proxy);
      final indexPage = uri.pathSegments.length == 2;
      return await Isolate.run(() => _parse(text, series, indexPage));
    } on FormatException {
      return null;
    } on Exception {
      if (identical(_pages[uri]?.age, age)) _pages.remove(uri);
      return null;
    }
  }

  static _Page? _parse(String html, String series, bool indexPage) {
    const marker = '_ROUTER_DATA = ';
    final start = html.indexOf(marker);
    if (start < 0) return null;
    final end = html.indexOf(RegExp(r';(?:\r?\n|</script>)'), start);
    if (end < 0) return null;
    final state = jsonDecode(html.substring(start + marker.length, end));
    if (state case {'loaderData': Map loaders}) {
      final matches = loaders.values.whereType<Map>().where(
        (r) => r['isSuccess'] == true && r['series_id'] == series,
      );
      if (matches.length != 1) return null;
      final data = matches.single;
      final vid = data['vid'];
      final bindings = data['accessibleEpisodeTargets'];
      if (vid is! String ||
          !_alias.hasMatch(vid) ||
          bindings is! Map ||
          bindings.length > 4000) {
        return null;
      }
      final targets = <String, String>{};
      for (final entry in bindings.entries) {
        final alias = entry.key, id = entry.value;
        if (id is! String ||
            !_id.hasMatch(id) ||
            alias is! String ||
            !_alias.hasMatch(alias) ||
            targets.containsKey(id)) {
          return null;
        }
        targets[id] = alias;
      }
      final currentId = bindings[vid];
      if (currentId is! String) return null;
      final count = switch (data['seriesDetail']) {
        {'series_id': final id, 'episode_cnt': int n}
            when id == series && n > 0 && n <= 4000 =>
          n,
        _ => null,
      };
      if (data['seriesDetail'] != null && count == null) return null;
      final nodes = _structuredData(html);
      final summaries = data['episodeSummaries'];
      final rows = summaries is List
          ? summaries.whereType<Map>().where((e) => e['item_id'] == vid)
          : const <Map>[];
      if (rows.length > 1) return null;
      final summary = rows.firstOrNull;
      final video = _publishedVideo(nodes, data, series, vid, summary);
      final number =
          video?.number ??
          (data['publicVideoSeo'] == null
              ? _websiteEpisodeNumber(nodes, series, vid)
              : null);
      if (summary != null &&
          number != null &&
          summary['episode_no'] != number) {
        return null;
      }
      if (count != null && (targets.length > count || (number ?? 0) > count)) {
        return null;
      }
      return (
        // The series page resolves future choices. Each episode page only
        // needs its own verified pair after validating the complete index.
        targets: indexPage ? targets : {currentId: vid},
        current: vid,
        number: number,
        count: count,
        video: video?.source,
      );
    }
    return null;
  }

  static Iterable<Map> _structuredData(String html) {
    final script = RegExp(r'<script\b[^>]*\btype="application/ld\+json"[^>]*>')
        .allMatches(html);
    if (script.length != 1) return const [];
    final start = script.single.end;
    final end = html.indexOf('</script>', start);
    if (end < 0) return const [];
    final document = jsonDecode(html.substring(start, end));
    if (document is! Map || document['@graph'] is! List) return const [];
    return (document['@graph'] as List).whereType<Map>();
  }

  // Website-only episodes lack TVEpisode metadata. Their breadcrumbs bind
  // the series detail URL and the numbered episode to the canonical page.
  static int? _websiteEpisodeNumber(
    Iterable<Map> nodes,
    String series,
    String vid,
  ) {
    final page = 'https://$_host/player/$series/$vid';
    final detail = 'https://$_host/detail?series_id=$series';
    final web = nodes.where((n) => n['@type'] == 'WebPage').singleOrNull;
    if (web?['@id'] != '$page#webpage' || web?['url'] != page) return null;
    final crumbs = nodes
        .where((n) => n['@type'] == 'BreadcrumbList')
        .singleOrNull;
    if (crumbs?['itemListElement']
        case [
          _,
          {'@type': 'ListItem', 'position': 2, 'item': final parent},
          {
            '@type': 'ListItem',
            'position': 3,
            'item': final item,
            'name': String label,
          },
        ]
        when parent == detail && item == page) {
      final match = RegExp(r'^第([1-9]\d{0,3})集$').firstMatch(label);
      if (match != null) return int.parse(match[1]!);
    }
    return null;
  }

  static ({int number, PlaybackSource source})? _publishedVideo(
    Iterable<Map> nodes,
    Map data,
    String series,
    String vid,
    Map? summary,
  ) {
    final public = data['publicVideoSeo'];
    if (public is! Map ||
        public['available'] != true ||
        public['seriesId'] != series ||
        public['itemId'] != vid) {
      return null;
    }
    final page = 'https://$_host/player/$series/$vid';
    final detail = 'https://$_host/detail?series_id=$series';
    final episodes = nodes.where((n) => n['@id'] == '$page#episode');
    final videos = nodes.where((n) => n['@id'] == '$page#video');
    if (episodes.length != 1 || videos.length != 1) return null;
    Object? reference(Object? item) => item is Map ? item['@id'] : null;
    final episode = episodes.single;
    final video = videos.single;
    final number = episode['episodeNumber'];
    final address = video['contentUrl'];
    final parent = reference(episode['partOfSeries']);
    if (episode['partOfSeason'] == null) {
      if (parent != '$detail#series') return null;
    } else {
      if (reference(episode['partOfSeason']) != '$detail#season') return null;
      if (episode['partOfSeries'] != null) {
        const prefix = 'https://$_host/#series-group-';
        final season = nodes
            .where((n) => n['@id'] == '$detail#season')
            .singleOrNull;
        if (parent is! String ||
            !parent.startsWith(prefix) ||
            !_id.hasMatch(parent.substring(prefix.length)) ||
            season?['@type'] != 'TVSeason' ||
            reference(season?['partOfSeries']) != parent) {
          return null;
        }
      }
    }
    if (episode['@type'] != 'TVEpisode' ||
        episode['url'] != page ||
        number is! int ||
        number <= 0 ||
        reference(episode['video']) != '$page#video' ||
        video['@type'] != 'VideoObject' ||
        video['url'] != page ||
        reference(video['about']) != '$page#episode' ||
        address is! String ||
        address != 'https://$_host/video/public/$vid/360p.mp4') {
      return null;
    }
    // New releases may have no plot summaries yet. The episode number and
    // linked VideoObject still have to agree with the requested publication.
    final seconds = summary?['duration_seconds'] ?? public['durationSeconds'];
    if (seconds is! num ||
        !seconds.isFinite ||
        seconds < 1 ||
        seconds > 86400) {
      return null;
    }
    return (
      number: number,
      source: PlaybackSource(
        address,
        preview: true,
        publicVideo: true,
        publishedMs: (seconds * 1000).round(),
      ),
    );
  }
}
