import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import 'discovery.dart';
import 'hongguo_search.dart';
import 'hongguo_series.dart';
import 'src/rust/api/discovery.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/theater.dart';
import 'episode_media.dart';
import 'playback_handoff.dart';
import 'publisher_sources.dart';
import 'related_titles.dart';
import 'search.dart';
import 'season_identity.dart';
import 'series_cache.dart';
import 'startup_recommendations.dart';
import 'viewing_interests.dart';

enum Publisher { hongguo, comic }

typedef DramaDetailsData = ({
  String? synopsis,
  List<String> tags,
  int? episodeCount,
});

class Library extends ChangeNotifier {
  Library(
    this.disk, {
    Future<PublicSearch> Function(String query)? appSearch,
    this.seriesLoader = hydrateHongguoSeries,
  }) : _appSearch = appSearch ?? searchHongguoApp;

  final SharedPreferencesAsync disk;
  final Future<PublicSearch> Function(String query) _appSearch;
  final Future<Drama> Function(Drama) seriesLoader;
  final _seriesRequests = <String, Future<Drama>>{};
  final _searchRequests = <String, Future<List<Drama>>>{};
  final _castRequests = <String, Future<List<PublicCastMember>>>{};
  final _detailRequests = <String, Future<void>>{};
  final _details = <String, PublicTitle>{};
  final _featured = <Publisher?, String>{};
  static const _historyKey = 'history.v1.builtin.public.v1';
  static const _favoritesKey = 'favorites.v1';
  final _favorites = ValueNotifier<Set<String>>(const {});
  ValueListenable<Set<String>> get favorites => _favorites;
  static const _searchesKey = 'searches.v1';
  final _searches = ValueNotifier<List<String>>(const []);
  ValueListenable<List<String>> get recentSearches => _searches;
  Future<void> _searchWrites = Future.value();
  Future<void> _favoriteWrites = Future.value();
  bool _favoritesUnreadable = false;
  final _random = Random();
  late int _discoverySeed = _random.nextInt(0x7fffffff);
  static const _discoveryKey = 'discovery.public.v1';
  final _online = <String, PublicTitle>{};
  Map<String, String> _descriptions = const {};
  Map<String, String> _bundledSynopses = const {};
  final _cast = <String, List<PublicCastMember>>{};
  List<String> _popular = const [];
  int? chartsUpdated;
  Future<bool>? _refreshingCharts;
  final _catalogChanges = ValueNotifier(0);
  Listenable get catalogChanges => _catalogChanges;
  bool isOnlineTitle(String id) =>
      _online.containsKey(id) && !posters.containsKey(id);
  String? descriptionFor(Drama drama) =>
      _descriptions[catalogId(drama.id)] ??
      _online[drama.id]?.description ??
      _bundledSynopses[catalogId(drama.id)] ??
      _details[catalogId(drama.id)]?.description;

  DramaDetailsData localDetailsFor(Drama drama) {
    final id = catalogId(drama.id);
    final synopsis = descriptionFor(drama)?.trim();
    return (
      synopsis: synopsis?.isNotEmpty == true ? synopsis : null,
      tags: {
        for (final tag in [
          ...drama.tags,
          ...?byId[id]?.tags,
          ...?_online[id]?.tags,
          ...?_details[id]?.tags,
        ])
          if (tag.trim().isNotEmpty) tag.trim(),
      }.toList(growable: false),
      episodeCount:
          drama.episodeCount ??
          (id == drama.id
              ? _details[id]?.episodeCount ?? _online[id]?.episodeCount
              : null),
    );
  }

  Future<DramaDetailsData> detailsFor(Drama drama) async {
    final id = catalogId(drama.id);
    if (!_hongguoSeriesId.hasMatch(id) || _details.containsKey(id)) {
      return localDetailsFor(drama);
    }
    final local = localDetailsFor(drama);
    if (_online.containsKey(id) && local.synopsis != null) return local;

    await _detailRequests.putIfAbsent(id, () async {
      try {
        final title = byId[id]?.title ?? drama.title;
        final payload = await loadPublicSearch(title, 1);
        final result = await decodePublicSearch(json: payload);
        final published = result.titles
            .where((title) => title.id == id)
            .firstOrNull;
        if (published != null) {
          if (_details.length >= 64) _details.remove(_details.keys.first);
          _details[id] = published;
        }
      } finally {
        _detailRequests.remove(id);
      }
    });
    return localDetailsFor(drama);
  }

  Future<List<PublicCastMember>> castFor(Drama drama) async {
    final id = catalogId(drama.id);
    if (!RegExp(r'^\d{1,30}$').hasMatch(id)) return const [];
    if (_cast[id] case final saved?) return saved;
    return _castRequests.putIfAbsent(
      id,
      () => _loadCast(id).whenComplete(() {
        _castRequests.remove(id);
      }),
    );
  }

  Future<List<PublicCastMember>> _loadCast(String id) async {
    final credits = await loadPublicCast(id);
    if (_cast.length >= 32 && !_cast.containsKey(id)) {
      _cast.remove(_cast.keys.first);
    }
    return _cast[id] = credits;
  }

  List<Drama> get catalog => [
    ...dramas,
    for (final id in _popular)
      if (isOnlineTitle(id)) ?byId[id],
    for (final id in favorites.value)
      if (!posters.containsKey(id) && !_popular.contains(id)) ?byId[id],
  ];
  List<Drama> dramas = const [];
  List<Drama> downloadCatalog = const [];
  List<Progress> _history = const [];
  Map<String, Progress>? _latestByDrama;
  List<Progress> get history => _history;
  set history(List<Progress> entries) {
    _history = List.unmodifiable(entries);
    _latestByDrama = null;
  }

  Map<String, Progress> get latestByDrama => _latestByDrama ??= () {
    final result = <String, Progress>{};
    for (final entry in _history) {
      result.putIfAbsent(entry.drama, () => entry);
    }
    return Map<String, Progress>.unmodifiable(result);
  }();
  Map<String, Drama> byId = const {};
  Map<String, Publisher> publishers = const {};
  Map<String, String> posters = const {};
  Map<String, String> _catalogIds = const {};
  Map<String, List<Drama>> _editions = const {};
  final _hydrated = <String, Drama>{};
  final _hydratedAt = <String, int>{};
  Future<void> _seriesWrites = Future.value();
  Map<String, Drama>? _seasonCatalog;
  final _seasonLists = <String, List<Drama>>{};
  bool _seriesWriteQueued = false;
  final _searchCache = <String, ({int at, List<String> ids})>{};
  String catalogId(String id) => _catalogIds[id] ?? id;
  static final _hongguoSeriesId = RegExp(r'^\d{4,30}$');
  static const _maxSeasonLists = 64;

  bool canLoadEpisodes(Drama drama) =>
      !kIsWeb &&
      publishers.containsKey(drama.id) &&
      catalogId(drama.id) == drama.id &&
      _hongguoSeriesId.hasMatch(drama.id);

  /// Cached episode lists are refreshed after half a day. A missing or
  /// future timestamp is treated as stale so clock changes cannot pin an old
  /// list forever.
  bool shouldRefreshSeries(String id) {
    final savedAt = _hydratedAt[id];
    if (savedAt == null) return true;
    final age = DateTime.now().millisecondsSinceEpoch ~/ 1000 - savedAt;
    return age < 0 || age >= const Duration(hours: 12).inSeconds;
  }

  Future<Drama> loadSeries(Drama drama) => _seriesRequests.putIfAbsent(
    drama.id,
    () => _loadSeries(drama).whenComplete(() {
      _seriesRequests.remove(drama.id);
    }),
  );

  Future<Drama> _loadSeries(Drama drama) async {
    final loaded = await seriesLoader(drama);
    adopt(loaded);
    return loaded;
  }

  Future<EpisodeChoice?> resolveHandoff(PlaybackHandoff handoff) async {
    var drama = byId[handoff.drama];
    int? playable(Drama? title) {
      if (title == null) return null;
      final index = title.startingIndex(selectedId: handoff.episode);
      if (index == null) return null;
      final file = title.episodes[index];
      final duration = file.durationMs;
      if (file.needsHongguoAppStream) {
        final listed = file.listedMs;
        if (file.isPreview &&
            listed != null &&
            ((listed - handoff.durationMs).abs() > 1000 ||
                handoff.positionMs >= listed)) {
          return null;
        }
      } else if (duration != null &&
          ((duration - handoff.durationMs).abs() > 1000 ||
              handoff.positionMs >= duration)) {
        return null;
      }
      return index;
    }

    var index = playable(drama);
    if (index != null && drama != null) return (season: drama, index: index);
    if (kIsWeb || !_hongguoSeriesId.hasMatch(handoff.drama)) return null;
    if (drama == null) {
      drama = Drama(
        id: handoff.drama,
        title: handoff.drama,
        tags: const [],
        episodes: const [],
      );
    } else if (!canLoadEpisodes(drama)) {
      return null;
    }
    drama = await loadSeries(drama);
    index = playable(drama);
    return index == null ? null : (season: drama, index: index);
  }

  List<Drama> editionsFor(Drama drama) =>
      _editions[catalogId(drama.id)]
          ?.map((edition) => byId[edition.id] ?? edition)
          .toList(growable: false) ??
      [drama];
  Drama guestEdition(Drama drama) {
    if (drama.fullEpisodes.isNotEmpty ||
        drama.episodes.any((e) => e.playsHongguoApp)) {
      return drama;
    }
    return editionsFor(drama)
            .where((d) => d.fullEpisodes.isNotEmpty)
            .firstOrNull ??
        drama;
  }

  List<Drama> localSearch(String keyword) =>
      rankSearchResults(keyword, byId.values, descriptionOf: descriptionFor);

  /// Uses the signed App keyword index first and the public website index as
  /// a fallback. Results are folded into the same catalog entries as the
  /// charts, so a searched title opens with the normal episode lookup.
  Future<List<Drama>> searchOnline(String keyword) async {
    final query = keyword.trim();
    if (query.runes.length < 2) return localSearch(query);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final cached = _searchCache[query];
    if (cached != null && now >= cached.at && now - cached.at < 60) {
      final items = [for (final id in cached.ids) ?byId[id]];
      if (items.length == cached.ids.length) return items;
    }
    return _searchRequests.putIfAbsent(
      query,
      () => _search(query).whenComplete(() {
        _searchRequests.remove(query);
      }),
    );
  }

  Future<List<Drama>> _search(String query) async {
    final titles = await _remoteSearch(query);
    if (titles.isNotEmpty) {
      _addOnlineTitles(titles);
      _catalogChanges.value++;
    }
    final ranked = rankSearchResults(
      query,
      byId.values,
      descriptionOf: descriptionFor,
    );
    if (titles.isNotEmpty && ranked.isNotEmpty) {
      _searchCache[query] = (
        at: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ids: [for (final drama in ranked) drama.id],
      );
      while (_searchCache.length > 20) {
        _searchCache.remove(_searchCache.keys.first);
      }
    }
    return ranked;
  }

  Future<List<PublicTitle>> _remoteSearch(String query) async {
    var appSucceeded = false;
    if (!kIsWeb) {
      try {
        final result = await _appSearch(query);
        if (result.titles.isNotEmpty) return result.titles;
        appSucceeded = true;
      } catch (_) {
        // The website index is still an independent fallback.
      }
    }
    try {
      return await _websiteSearch(query);
    } catch (_) {
      // An authoritative empty App answer must not become a network warning
      // just because the legacy website endpoint is also unhealthy.
      if (appSucceeded) return const <PublicTitle>[];
      rethrow;
    }
  }

  Future<List<PublicTitle>> _websiteSearch(String query) async {
    final payload = await loadPublicSearch(query, 1);
    final result = await decodePublicSearch(json: payload);
    final titles = [...result.titles];
    if (result.pages > 1) {
      final last = min(result.pages, 5);
      final extra = await Future.wait([
        for (var page = 2; page <= last; page++)
          () async {
            try {
              final json = await loadPublicSearch(query, page);
              return (await decodePublicSearch(json: json)).titles;
            } catch (_) {
              return const <PublicTitle>[];
            }
          }(),
      ]);
      for (final page in extra) {
        titles.addAll(page);
      }
    }
    return titles;
  }

  /// Replaces one title after its complete episode list has been fetched.
  /// The catalog order and the online/favorite maps remain untouched. The
  /// episode list is cached so playback still works after a cold start.
  void adopt(Drama drama) {
    _hydrated[drama.id] = drama;
    _hydratedAt[drama.id] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    byId = {...byId, drama.id: drama};
    if (_hydrated.length > maxCachedSeries) {
      final oldest = _hydratedAt.keys
          .where((id) => id != drama.id)
          .reduce((a, b) => _hydratedAt[a]! <= _hydratedAt[b]! ? a : b);
      final evicted = _hydrated.remove(oldest)!;
      _hydratedAt.remove(oldest);
      if (!posters.containsKey(oldest)) {
        // Retain title-level history signals without pinning its episode list.
        byId[oldest] = Drama(
          id: oldest,
          title: evicted.title,
          tags: evicted.tags,
          cover: evicted.cover,
          seriesGroup: evicted.seriesGroup,
          seasonNumber: evicted.seasonNumber,
          episodeCount: evicted.episodeCount,
          episodes: const [],
        );
      }
    }
    dramas = [for (final item in dramas) item.id == drama.id ? drama : item];
    downloadCatalog = [
      for (final item in downloadCatalog) item.id == drama.id ? drama : item,
    ];
    unawaited(_persistHydrated());
    _catalogChanges.value++;
    notifyListeners();
  }

  bool historyDamaged = false;
  bool writeFailed = false;
  Future<void> _writes = Future.value();
  bool _historyWriteQueued = false;
  Future<void> get pendingWrites => _writes;

  Future<Map<String, String>> _loadBundledSynopses() async {
    try {
      final file = jsonDecode(
        await rootBundle.loadString('assets/publishers/hongguo-synopses.json'),
      ) as Map<String, dynamic>;
      if (file['version'] == 1) {
        return Map<String, String>.from(file['synopses'] as Map);
      }
    } catch (_) {
      // An older offline asset cache can still use public metadata on demand.
    }
    return const {};
  }

  Future<void> restore() async {
    await _seriesWrites;
    _online.clear();
    _descriptions = const {};
    _popular = const [];
    _hydrated.clear();
    _hydratedAt.clear();
    chartsUpdated = null;
    final titles = <String, Drama>{};
    final origins = <String, Publisher>{};
    final covers = <String, String>{};
    final catalogs = <List<Drama>>[];
    final previousCuts = <Drama>[];
    Future<List<Drama>> loadCatalog(String path) async {
      final data = await rootBundle.load(path);
      return parseCatalog(bytes: Uint8List.sublistView(data));
    }

    final (supplemental, renditionJson, synopses, sources) = await (
      kIsWeb
          ? Future.value(const <Drama>[])
          : loadCatalog('assets/publishers/flickreels.json'),
      rootBundle.loadString('assets/renditions/index.json'),
      _loadBundledSynopses(),
      Future.wait([
        for (final category in Publisher.values)
          loadCatalog('assets/catalogs/${category.name}.json'),
      ]),
    ).wait;
    final bySeries = {for (final series in supplemental) series.id: series};
    final renditions = jsonDecode(renditionJson) as Map<String, dynamic>;
    _bundledSynopses = synopses;
    for (final (i, category) in Publisher.values.indexed) {
      final source = sources[i];
      if (source.isEmpty) throw const FormatException('Empty Hongguo category');
      final items = <Drama>[];
      for (final record in source) {
        final drama = record.forPlayback(
          renditions,
          supportsCenc: !kIsWeb,
          hongguoSeries: !kIsWeb,
          supplemental: bySeries[record.id]?.episodes ?? const [],
        );
        if (record.episodes.any(
          (e) =>
              e.isPreview && drama.fullEpisodes.any((full) => full.id == e.id),
        )) {
          previousCuts.add(
            record.forPlayback(renditions, supportsCenc: !kIsWeb),
          );
        }
        if (titles.containsKey(drama.id)) {
          throw const FormatException('Duplicate title ID');
        }
        items.add(drama);
        covers[drama.id] =
            'assets/posters/${category.name}-${drama.publishedIds!.first}.webp';
        titles[drama.id] = drama;
        origins[drama.id] = category;
      }
      catalogs.add(items);
    }
    final catalogIds = <String, String>{};
    final editions = <String, List<Drama>>{};
    if (!kIsWeb) {
      for (final source in await PublisherSource.sources) {
        if (source.editionId == source.catalogId) continue;
        final original = titles[source.catalogId];
        final edition = bySeries[source.editionId]?.forPlayback(renditions);
        if (original == null ||
            edition == null ||
            titles.containsKey(edition.id)) {
          throw const FormatException('Invalid publisher edition');
        }
        titles[edition.id] = edition;
        origins[edition.id] = origins[original.id]!;
        covers[edition.id] = covers[original.id]!;
        catalogIds[edition.id] = original.id;
        (editions[original.id] ??= [original]).add(edition);
      }
    }
    _catalogIds = catalogIds;
    _editions = editions;
    byId = titles;
    dramas = [
      for (var rank = 0; catalogs.any((items) => rank < items.length); rank++)
        for (final items in catalogs)
          if (rank < items.length) items[rank],
    ];
    publishers = origins;
    downloadCatalog = [...previousCuts, ...titles.values];
    posters = covers;
    await Future.wait([restoreFavorites(), _restoreSearches()]);
    await _restoreCharts();
    await _restoreSeriesCache();
    await _writes;
    try {
      final encoded = await disk.getString(_historyKey);
      if (encoded != null && encoded.length > 2 << 20) {
        throw const FormatException();
      }
      final stored = encoded == null
          ? const <Progress>[]
          : await unpackHistory(bytes: base64Decode(encoded));
      // Use the merged catalog: an online or hydrated title is not part of the
      // bundle-only `titles` map, but its progress is still valid.
      history = stored
          .where(
            (p) => byId[p.drama]?.publishedIds?.contains(p.episode) == true,
          )
          .toList();
      historyDamaged = false;
    } catch (_) {
      historyDamaged = true;
    }
  }

  Future<void> _restoreSearches() async {
    try {
      final stored = await disk.getStringList(_searchesKey);
      if (stored == null) return;
      _searches.value = List.unmodifiable(
        await updateSearchHistory(
          history: stored,
          action: SearchHistoryAction.add,
          keyword: '',
        ),
      );
    } catch (_) {
      // Leave the search field usable if local storage is unavailable.
    }
  }

  Future<void> changeSearches(
    SearchHistoryAction action, [
    String keyword = '',
  ]) {
    final operation = _searchWrites.then((_) async {
      final next = await updateSearchHistory(
        history: _searches.value,
        action: action,
        keyword: keyword,
      );
      if (listEquals(next, _searches.value)) return;
      await disk.setStringList(_searchesKey, next);
      _searches.value = List.unmodifiable(next);
    });
    _searchWrites = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> _restoreCharts() async {
    try {
      final cached = await disk.getString(_discoveryKey);
      if (cached != null) {
        final charts = await decodePublicCharts(json: cached);
        _applyCharts(charts);
      }
    } catch (_) {
      // A fresh request can replace an unreadable discovery cache.
    }
    final saved = await Future.wait(
      favorites.value.map((id) async {
        if (byId.containsKey(id)) return null;
        try {
          final record = await disk.getString('$_discoveryKey.favorite.$id');
          if (record == null) return null;
          final charts = await decodePublicCharts(json: record);
          return charts.titles.where((title) => title.id == id).singleOrNull;
        } catch (_) {
          return null;
        }
      }),
    );
    final titles = saved.nonNulls.toList();
    if (titles.isNotEmpty) _addOnlineTitles(titles);
  }

  Future<bool> refreshCharts() => _refreshingCharts ??= _fetchCharts()
      .whenComplete(() => _refreshingCharts = null);

  Future<bool> _fetchCharts() async {
    try {
      final payload = await loadPublicCharts();
      final charts = await decodePublicCharts(json: payload);
      _applyCharts(charts);
      await disk.setString(_discoveryKey, payload).catchError((Object _) {});
      return true;
    } catch (_) {
      return false;
    }
  }

  void _applyCharts(PublicCharts charts) {
    _searchCache.clear();
    chartsUpdated = charts.updated;
    _descriptions = {
      for (final title in charts.titles) title.id: ?title.description,
    };
    _popular = charts.titles.map((title) => title.id).toList();
    final retained = {
      ..._popular,
      ...favorites.value,
      for (final entry in history) entry.drama,
    };
    for (final id
        in _online.keys.where((id) => !retained.contains(id)).toList()) {
      if (_hydrated.containsKey(id) || _seriesRequests.containsKey(id)) {
        continue;
      }
      _online.remove(id);
      byId.remove(id);
      publishers.remove(id);
    }
    _addOnlineTitles(charts.titles, fromChart: true);
    _catalogChanges.value++;
  }

  void _addOnlineTitles(List<PublicTitle> titles, {bool fromChart = false}) {
    if (titles.isEmpty) return;
    final current = {...byId};
    final origins = {...publishers};
    for (final title in titles) {
      if (posters.containsKey(title.id)) continue;
      if (!fromChart &&
          _popular.contains(title.id) &&
          _online.containsKey(title.id)) {
        continue;
      }
      _online.remove(title.id);
      _online[title.id] = title;
      if (fromChart || title.comic || !origins.containsKey(title.id)) {
        origins[title.id] = title.comic ? Publisher.comic : Publisher.hongguo;
      }
      // Keep published episode IDs from previously opened titles.
      if (current.containsKey(title.id)) continue;
      current[title.id] = Drama(
        id: title.id,
        title: title.title,
        tags: title.tags,
        cover: title.cover,
        episodeCount: title.episodeCount,
        publishedIds: const [],
        episodes: const [],
      );
    }
    // Bound search-only metadata, including the index used by recommendations.
    // Keep the entire current response and every title with user state.
    const searchLimit = 384;
    if (!fromChart && _online.length > searchLimit) {
      final retained = {
        ..._popular,
        ...favorites.value,
        ..._hydrated.keys,
        ..._seriesRequests.keys,
        for (final entry in history) entry.drama,
      };
      final disposable = _online.keys
          .where((id) => !retained.contains(id))
          .toList();
      // The new titles were moved to the end in response order.
      final keep = max(searchLimit, titles.length);
      for (final id in disposable.take(max(0, disposable.length - keep))) {
        _online.remove(id);
        current.remove(id);
        origins.remove(id);
      }
    }
    byId = current;
    publishers = origins;
  }

  Future<void> _restoreSeriesCache() async {
    try {
      final encoded = await disk.getString(seriesCacheKey);
      if (encoded == null) return;
      final cached = decodeSeriesCache(encoded);
      if (cached.isEmpty) return;
      final current = {...byId};
      final origins = {...publishers};
      for (final entry in cached) {
        final saved = entry.drama;
        final listed = current[saved.id];
        // Older installs cached only metadata. Keep the current catalog's
        // preview sources in that case and overlay the cached episode list
        // when the anonymous app supplied one.
        final existingMedia = {
          for (final episode in listed?.episodes ?? const <Episode>[])
            if (episode.isFullLength ||
                episode.isPreview ||
                episode.playsHongguoApp)
              episode.id: episode,
        };
        final episodes = saved.episodes.isEmpty
            ? listed?.episodes ?? const <Episode>[]
            : [
                for (final episode in saved.episodes)
                  existingMedia[episode.id] ?? episode,
              ];
        final order = <String>{
          ...?listed?.publishedIds,
          ...?saved.publishedIds,
        };
        final drama = Drama(
          id: saved.id,
          title: listed?.title ?? saved.title,
          tags: listed != null && listed.tags.isNotEmpty
              ? listed.tags
              : saved.tags,
          cover: listed?.cover ?? saved.cover,
          seriesGroup: listed?.seriesGroup ?? saved.seriesGroup,
          seasonNumber: listed?.seasonNumber ?? saved.seasonNumber,
          episodeCount: [
            if (saved.episodeCount != null) saved.episodeCount!,
            if (listed?.episodeCount != null) listed!.episodeCount!,
            order.length,
          ].reduce(max),
          publishedIds: order.isEmpty ? null : order.toList(),
          episodes: episodes,
        );
        _hydrated[drama.id] = drama;
        _hydratedAt[drama.id] = entry.savedAt;
        current[drama.id] = drama;
        origins.putIfAbsent(
          drama.id,
          () => entry.comic ? Publisher.comic : Publisher.hongguo,
        );
        dramas = [
          for (final item in dramas) item.id == drama.id ? drama : item,
        ];
        downloadCatalog = [
          for (final item in downloadCatalog)
            item.id == drama.id ? drama : item,
        ];
      }
      byId = current;
      publishers = origins;
      notifyListeners();
    } catch (_) {
      // The current catalog still resolves titles when legacy data is damaged.
    }
  }

  Future<void> _persistHydrated() {
    if (_seriesWriteQueued) return _seriesWrites;
    _seriesWriteQueued = true;
    _seriesWrites = _seriesWrites.then((_) async {
      _seriesWriteQueued = false;
      try {
        final snapshot = [
          for (final entry in _hydrated.entries)
            CachedSeries(
              drama: entry.value,
              savedAt: _hydratedAt[entry.key] ?? 0,
              comic: publishers[entry.key] == Publisher.comic,
            ),
        ];
        await disk.setString(seriesCacheKey, encodeSeriesCache(snapshot));
      } catch (_) {
        // In-memory playback remains available if persistence fails.
      }
    });
    return _seriesWrites;
  }

  Future<void> _readFavorites() async {
    final saved = await disk.getString(_favoritesKey);
    final ids = saved == null ? const [] : jsonDecode(saved);
    if (ids is! List || ids.any((id) => id is! String || id.isEmpty)) {
      throw const FormatException('Invalid favorites');
    }
    _favorites.value = Set.unmodifiable(ids.cast<String>());
    _favoritesUnreadable = false;
  }

  Future<void> restoreFavorites() async {
    await _favoriteWrites;
    try {
      await _readFavorites();
    } catch (_) {
      _favoritesUnreadable = true;
    }
  }

  Future<void> toggleFavorite(String id) {
    final write = _favoriteWrites.then((_) async {
      if (_favoritesUnreadable) await _readFavorites();
      final next = Set<String>.of(_favorites.value);
      final removed = next.remove(id);
      if (!removed) {
        next.add(id);
        if (_online[id] case final title?) {
          await disk.setString(
            '$_discoveryKey.favorite.$id',
            jsonEncode({
              'updated': chartsUpdated ?? 1,
              'titles': [chartRecord(title)],
            }),
          );
        }
      }
      await disk.setString(_favoritesKey, jsonEncode(next.toList()));
      _favorites.value = Set.unmodifiable(next);
      if (removed && _online.containsKey(id)) {
        await disk
            .remove('$_discoveryKey.favorite.$id')
            .catchError((Object _) {});
      }
    });
    _favoriteWrites = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  Progress? latest(String id, [String? episode]) => episode == null
      ? latestByDrama[id]
      : history.where((p) => p.drama == id && p.episode == episode).firstOrNull;

  Progress? latestPlayable(Drama drama) => history
      .where(
        (p) =>
            p.drama == drama.id &&
            drama.episodes.any(
              (e) => e.id == p.episode && (e.isFullLength || e.playsHongguoApp),
            ),
      )
      .firstOrNull;

  List<Drama> seasonsFor(Drama drama) {
    if (!identical(_seasonCatalog, byId)) {
      _seasonCatalog = byId;
      _seasonLists.clear();
    }
    if (_seasonLists.length >= _maxSeasonLists &&
        !_seasonLists.containsKey(drama.id)) {
      _seasonLists.remove(_seasonLists.keys.first);
    }
    return _seasonLists.putIfAbsent(drama.id, () {
      final original = byId[catalogId(drama.id)] ?? drama;
      final seasons = <int, List<Drama>>{};
      for (final season in byId.values) {
        if (catalogId(season.id) != season.id ||
            publishers[season.id] != publishers[original.id] ||
            !original.sharesSeries(season)) {
          continue;
        }
        (seasons[season.seasonIdentity.number] ??= []).add(season);
      }
      final current = original.seasonIdentity.number;
      // Multiple editions listed under the same name/season cannot identify a sequel.
      if ((seasons[current]?.length ?? 0) > 1) return [drama];
      return [
        drama,
        for (final entry in seasons.entries)
          if (entry.key != current && entry.value.length == 1)
            guestEdition(entry.value.single),
      ]..sort(
        (a, b) => a.seasonIdentity.number.compareTo(b.seasonIdentity.number),
      );
    });
  }

  Drama? neighboringSeason(Drama drama, int offset) {
    final seasons = seasonsFor(drama);
    final target = drama.seasonIdentity.number + offset;
    return seasons.where((s) => s.seasonIdentity.number == target).singleOrNull;
  }

  Future<Drama?> followingSeason(Drama drama) async {
    var next = neighboringSeason(drama, 1);
    if (next == null && canLoadEpisodes(drama)) {
      await searchOnline(drama.seasonIdentity.base);
      next = neighboringSeason(drama, 1);
    }
    if (next != null &&
        next.boundaryEpisode(first: true) == null &&
        canLoadEpisodes(next)) {
      next = await loadSeries(next);
    }
    return next != null && drama.adjacentSeasonEpisode(next, 1) != null
        ? next
        : null;
  }

  Future<EpisodeChoice?> followingEpisode(
    EpisodeChoice from,
    Set<String> played,
    bool Function() active,
  ) async {
    final drama = from.season;
    final next = drama.nextEpisodeIndex(from.index);
    if (next != null) return (season: drama, index: next);
    if (!drama.endsSeasonAt(from.index) || !active()) return null;
    Drama? series;
    try {
      series = await followingSeason(drama);
    } catch (_) {
      // A locally available recommendation can still follow a season lookup failure.
    }
    if (!active()) return null;
    series ??= await nextDrama(drama, played, active: active);
    final first = series?.startingIndex();
    if (first == null || series == null || !active()) return null;
    return (season: series, index: first);
  }

  Future<Drama> resumeSeason(Drama drama) async {
    while (true) {
      final last = latestPlayable(drama);
      if (last == null || !last.completed) return drama;
      final index = drama.episodes.indexWhere((e) => e.id == last.episode);
      if (!drama.endsSeasonAt(index) ||
          drama.episodes[index].replacesShorterCut(last)) {
        return drama;
      }
      try {
        final next = await followingSeason(drama);
        if (next == null) return drama;
        drama = next;
      } catch (_) {
        return drama;
      }
    }
  }

  StartupRecommendations startupRecommendations() => StartupRecommendations(
    catalog: catalog,
    editions: editionsFor,
    isComic: (title) => publishers[title.id] == Publisher.comic,
    titleById: (id) => byId[catalogId(id)],
    history: history,
    favorites: favorites.value,
    popular: _popular,
    now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
  );

  Future<List<Drama>> ranked({
    Publisher? publisher,
    bool refresh = false,
  }) async {
    if (refresh) _discoverySeed = _random.nextInt(0x7fffffff);
    final candidates = catalog
        .where((d) => publisher == null || publishers[d.id] == publisher)
        .toList();
    final ordered = await _rank(
      candidates,
      previousLead: refresh ? _featured[publisher] : null,
    );
    if (ordered.isNotEmpty) _featured[publisher] = ordered.first.id;
    return ordered;
  }

  Future<List<Drama>> _rank(
    List<Drama> candidates, {
    String? previousLead,
  }) async {
    if (candidates.length < 2) return candidates;
    final interests = ViewingInterests(
      candidates: candidates,
      titleById: (id) => byId[catalogId(id)],
      history: history,
      favorites: favorites.value,
      now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final ids = await discoverTitles(
      candidates: [
        for (final drama in candidates) Candidate(id: drama.id, tags: const []),
      ],
      popular: _popular,
      seed: _discoverySeed,
      entries: const [],
      now: 0,
    );
    final fallback = {for (final (index, id) in ids.indexed) id: index};
    final ordered =
        [
          for (final (index, title) in candidates.indexed)
            (
              title: title,
              unavailable:
                  kIsWeb &&
                  !title.episodes.any(
                    (episode) =>
                        episode.url.isNotEmpty &&
                        (episode.isFullLength || episode.isPreview),
                  ),
              affinity: interests.affinity(title),
              seen: interests.recentlySeen(title) ? 1 : 0,
              order: fallback[title.id] ?? ids.length + index,
            ),
        ]..sort((a, b) {
          if (a.unavailable != b.unavailable) return a.unavailable ? 1 : -1;
          final seen = a.seen.compareTo(b.seen);
          if (seen != 0) return seen;
          final affinity = b.affinity.compareTo(a.affinity);
          return affinity != 0 ? affinity : a.order.compareTo(b.order);
        });
    final lead = ordered.first;
    if (lead.title.id == previousLead &&
        ordered[1].unavailable == lead.unavailable &&
        ordered[1].seen == lead.seen &&
        ordered[1].affinity == lead.affinity) {
      ordered[0] = ordered[1];
      ordered[1] = lead;
    }
    return [for (final item in ordered) item.title];
  }

  Future<Drama?> nextDrama(
    Drama from,
    Set<String> playedInSession, {
    required bool Function() active,
  }) async {
    final base = from.seasonIdentity;
    final clause = base.base.split(RegExp(r'[，,：:！？!?、。]')).first.trim();
    final query = clause != base.base && clause.length >= 2
        ? clause
        : from.tags.firstOrNull;
    if (canLoadEpisodes(from) && query != null && query.length >= 2) {
      try {
        await searchOnline(query);
      } catch (_) {
        /* Use the local catalog. */
      }
    }
    if (!active()) return null;
    (Publisher?, String) seriesKey(Drama d) =>
        (publishers[d.id], d.seriesGroup ?? d.seasonIdentity.key);
    final pool = <(Publisher?, String), Drama>{};
    for (final item in [
      ...catalog,
      ..._online.keys.map((id) => byId[id]).nonNulls,
    ]) {
      final d = guestEdition(item);
      if (catalogId(d.id) == catalogId(from.id) ||
          from.sharesSeries(d) ||
          (d.startingIndex() == null && !canLoadEpisodes(d))) {
        continue;
      }
      final key = seriesKey(d);
      final previous = pool[key];
      if (previous == null ||
          d.seasonIdentity.number < previous.seasonIdentity.number) {
        pool[key] = d;
      }
    }
    final ranked = await _rank(pool.values.toList());
    final order = {for (final (i, d) in ranked.indexed) d.id: i};
    final recent = {
      for (final (i, id) in playedInSession.indexed)
        if (byId[id] case final drama?) seriesKey(drama): i,
    };
    final related = relatedTitles(
      from: from,
      candidates: pool.values,
      historyRank: order,
      sessionRank: (d) => recent[seriesKey(d)] ?? -1,
      random: _random,
    );
    var lookups = 0;
    for (var next in related) {
      if (!active()) return null;
      if (next.startingIndex() == null) {
        if (lookups++ >= 3) continue;
        try {
          next = await loadSeries(next);
        } catch (_) {
          continue;
        }
      }
      if (active() && next.startingIndex() != null) return next;
    }
    return null;
  }

  Future<void> _persist() {
    if (_historyWriteQueued) return _writes;
    _historyWriteQueued = true;
    _writes = _writes.then((_) async {
      _historyWriteQueued = false;
      try {
        final data = await packHistory(entries: history);
        await disk.setString(_historyKey, base64Encode(data));
        if (writeFailed) {
          writeFailed = false;
          notifyListeners();
        }
      } catch (_) {
        writeFailed = true;
        notifyListeners();
      }
    });
    return _writes;
  }

  void record(Progress entry) {
    if (historyDamaged) return;
    history = [
      entry,
      ...history
          .where((p) => p.drama != entry.drama || p.episode != entry.episode)
          .take(511),
    ];
    scheduleMicrotask(notifyListeners);
    unawaited(_persist());
  }

  Future<void> clearHistory() async {
    history = [];
    historyDamaged = false;
    notifyListeners();
    await _persist();
  }

  /// Drops reconstructible caches when the platform reports memory pressure.
  void trimMemory() {
    _cast.clear();
    _details.clear();
    _searchCache.clear();
    _seasonLists.clear();
    _seasonCatalog = null;
  }
}
