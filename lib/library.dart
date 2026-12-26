import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import 'discovery.dart';
import 'hongguo_public.dart';
import 'hongguo_search.dart';
import 'hongguo_series.dart';
import 'src/rust/api/discovery.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/theater.dart';
import 'episode_media.dart';
import 'playback_handoff.dart';
import 'publisher_sources.dart';
import 'recommendation_rank.dart';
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
    DateTime Function()? clock,
  }) : _appSearch = appSearch ?? searchHongguoApp,
       _clock = clock ?? DateTime.now;

  final SharedPreferencesAsync disk;
  final Future<PublicSearch> Function(String query) _appSearch;
  final Future<Drama> Function(Drama) seriesLoader;
  final DateTime Function() _clock;
  final _seriesRequests = <String, Future<Drama>>{};
  final _searchRequests = <String, Future<List<Drama>>>{};
  final _castRequests = <String, Future<List<PublicCastMember>>>{};
  final _detailRequests = <String, Future<void>>{};
  final _details = <String, PublicTitle>{};
  final _featured = <Publisher?, String>{};
  static const _historyKey = 'history.v1.builtin.public.v1';
  static const _historyTitlesKey = 'history.titles.v1';
  static const _historyLimit = 512;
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
  int? _discoveryDay;
  int _refreshSeed = 0;
  static const _discoveryKey = 'discovery.public.v1';
  static const _lastCacheClearKey = 'cache.lastClear.v1';
  static const _lastStartupSeriesKey = 'recommendations.lastSeries.v1';
  static const _recommendationSkipsKey = 'recommendations.skips.v1';
  static const _maxRecommendationSkips = 128;
  final _recommendationSkips = <String, int>{};
  Future<void> _skipWrites = Future.value();
  static const cacheLifetime = Duration(days: 7);
  String? _lastStartupSeries;
  Future<void> _startupWrites = Future.value();
  int _cacheGeneration = 0;
  Future<void>? _clearingCache;
  Future<void> _cacheWrites = Future.value();
  final _online = <String, PublicTitle>{};
  Map<String, String> _descriptions = const {};
  Map<String, String> _bundledSynopses = const {};
  final _cast = <String, List<PublicCastMember>>{};
  Map<String, int> _popular = const {};
  int? chartsUpdated;
  Future<bool>? _refreshingCharts;
  final _catalogChanges = ValueNotifier(0);
  Listenable get catalogChanges => _catalogChanges;
  int get cacheGeneration => _cacheGeneration;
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

    final generation = _cacheGeneration;
    await _detailRequests.putIfAbsent(id, () async {
      try {
        final title = byId[id]?.title ?? drama.title;
        final payload = await loadPublicSearch(title, 1);
        final result = await decodePublicSearch(json: payload);
        final published = result.titles
            .where((title) => title.id == id)
            .firstOrNull;
        if (published != null && generation == _cacheGeneration) {
          if (_details.length >= 64) _details.remove(_details.keys.first);
          _details[id] = published;
        }
      } finally {
        if (generation == _cacheGeneration) _detailRequests.remove(id);
      }
    });
    return localDetailsFor(drama);
  }

  Future<List<PublicCastMember>> castFor(Drama drama) async {
    final id = catalogId(drama.id);
    if (!RegExp(r'^\d{1,30}$').hasMatch(id)) return const [];
    if (_cast[id] case final saved?) return saved;
    final generation = _cacheGeneration;
    return _castRequests.putIfAbsent(
      id,
      () => _loadCast(id, generation).whenComplete(() {
        if (generation == _cacheGeneration) _castRequests.remove(id);
      }),
    );
  }

  Future<List<PublicCastMember>> _loadCast(String id, int generation) async {
    final credits = await loadPublicCast(id);
    if (generation != _cacheGeneration) return credits;
    if (_cast.length >= 32 && !_cast.containsKey(id)) {
      _cast.remove(_cast.keys.first);
    }
    return _cast[id] = credits;
  }

  List<Drama> get catalog => [
    ...dramas,
    for (final id in _popular.keys)
      if (isOnlineTitle(id)) ?byId[id],
    for (final id in favorites.value)
      if (!posters.containsKey(id) && !_popular.containsKey(id)) ?byId[id],
  ];
  List<Drama> dramas = const [];
  List<Drama> downloadCatalog = const [];
  List<Progress> _history = const [];
  Map<String, Progress>? _latestByDrama;
  List<Progress> get history => _history;
  set history(Iterable<Progress> entries) {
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
  Map<String, Drama> _byId = const {};
  Map<String, Drama> get byId => _byId;
  set byId(Map<String, Drama> titles) {
    _seasonLists.clear();
    _byId = titles;
  }

  Map<String, Publisher> publishers = const {};
  Map<String, String> posters = const {};
  Map<String, String> _catalogIds = const {};
  Map<String, List<Drama>> _editions = const {};
  final _hydrated = <String, Drama>{};
  final _hydratedAt = <String, int>{};
  Map<String, Drama> _bundledTitles = const {};
  List<Drama> _bundledDownloads = const [];
  Future<void> _historyTitleWrites = Future.value();
  String? _savedHistoryTitles;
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

  Future<Drama> loadSeries(Drama drama) {
    final generation = _cacheGeneration;
    return _seriesRequests.putIfAbsent(drama.id, () async {
      try {
        final loaded = await Future.sync(() => seriesLoader(drama));
        if (generation == _cacheGeneration) adopt(loaded);
        return loaded;
      } finally {
        if (generation == _cacheGeneration) _seriesRequests.remove(drama.id);
      }
    });
  }

  Future<Drama> loadForPlayback(Drama drama, {String? selectedId}) async {
    final generation = _cacheGeneration;
    try {
      return await loadSeries(drama);
    } catch (_) {
      if (generation != _cacheGeneration ||
          !canLoadEpisodes(drama) ||
          drama.episodes.isNotEmpty) {
        rethrow;
      }
      final prior = latest(drama.id);
      if (selectedId == null && prior?.completed == true) rethrow;
      final premiere = await loadPublicPremiere(
        drama,
        resumeId: selectedId ?? prior?.episode,
      );
      if (premiere == null) rethrow;
      return premiere;
    }
  }

  Future<EpisodeChoice?> resolveHandoff(PlaybackHandoff handoff) async {
    var drama = byId[handoff.drama];
    int? playable(Drama? title) {
      if (title == null) return null;
      final index = title.startingIndex(selectedId: handoff.episode);
      if (index == null) return null;
      final file = title.episodes[index];
      final duration = file.durationMs;
      if (file.hasHongguoPublicVideo) return index;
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
    if (drama.coverage.full > 0 ||
        drama.coverage.demand > 0 ||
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
    final generation = _cacheGeneration;
    return _searchRequests.putIfAbsent(
      query,
      () => _search(query, generation).whenComplete(() {
        if (generation == _cacheGeneration) _searchRequests.remove(query);
      }),
    );
  }

  Future<List<Drama>> _search(String query, int generation) async {
    final titles = await _remoteSearch(query);
    if (generation != _cacheGeneration) return localSearch(query);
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
    _hydratedAt.remove(drama.id);
    _hydratedAt[drama.id] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final current = {...byId, drama.id: drama};
    if (_hydrated.length > maxCachedSeries) {
      final oldest = _hydratedAt.keys
          .where((id) => id != drama.id)
          .reduce((a, b) => _hydratedAt[a]! <= _hydratedAt[b]! ? a : b);
      final evicted = _hydrated.remove(oldest)!;
      _hydratedAt.remove(oldest);
      current[oldest] =
          _bundledTitles[oldest] ??
          _titleMetadata(evicted, episodeId: latestByDrama[oldest]?.episode);
    }
    _replaceSeries(current);
    unawaited(_persistHydrated());
    _catalogChanges.value++;
    notifyListeners();
  }

  // Replace only the catalog edition. A previous downloadable cut can share
  // its ID and must keep its own file metadata. Drop evicted lists everywhere.
  void _replaceSeries(Map<String, Drama> current) {
    Drama update(Drama item) =>
        identical(item, byId[item.id]) ? current[item.id] ?? item : item;
    dramas = dramas.map(update).toList(growable: false);
    downloadCatalog = downloadCatalog.map(update).toList(growable: false);
    byId = current;
  }

  bool historyDamaged = false;
  bool writeFailed = false;
  Future<void> _writes = Future.value();
  bool _historyWriteQueued = false;
  Future<void> get pendingWrites => _writes;

  Future<Map<String, String>> _loadBundledSynopses() async {
    try {
      final file = jsonDecode(
        await rootBundle.loadString(
          'assets/publishers/hongguo-synopses.json',
          cache: false,
        ),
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
    await _cacheWrites;
    _online.clear();
    _descriptions = const {};
    _popular = const {};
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
      rootBundle.loadString('assets/renditions/index.json', cache: false),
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
    _bundledTitles = Map.unmodifiable(titles);
    _bundledDownloads = [...previousCuts, ...titles.values];
    byId = titles;
    dramas = [
      for (var rank = 0; catalogs.any((items) => rank < items.length); rank++)
        for (final items in catalogs)
          if (rank < items.length) items[rank],
    ];
    publishers = origins;
    downloadCatalog = List.of(_bundledDownloads);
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
      history = stored;
      historyDamaged = false;
    } catch (_) {
      historyDamaged = true;
    }
    await _restoreHistoryTitles();
    await _restoreRecommendationSkips();
    try {
      _lastStartupSeries = await disk.getString(_lastStartupSeriesKey);
    } catch (_) {
      // The next draw can still use the restored viewing history.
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

  Future<bool> refreshCharts() {
    final generation = _cacheGeneration;
    return _refreshingCharts ??= _fetchCharts(generation).whenComplete(() {
      if (generation == _cacheGeneration) _refreshingCharts = null;
    });
  }

  Future<bool> _fetchCharts(int generation) async {
    try {
      final payload = await loadPublicCharts();
      final charts = await decodePublicCharts(json: payload);
      if (generation != _cacheGeneration) return false;
      _applyCharts(charts);
      await _writeCache(() async {
        if (generation == _cacheGeneration) {
          await disk.setString(_discoveryKey, payload);
        }
      }).catchError((Object _) {});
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
    _popular = {for (final (i, title) in charts.titles.indexed) title.id: i};
    final retained = {
      ..._popular.keys,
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
          _popular.containsKey(title.id) &&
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
        ..._popular.keys,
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
          for (final episode in listed?.catalogFiles ?? const <Episode>[])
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
      }
      _replaceSeries(current);
      publishers = origins;
      notifyListeners();
    } catch (_) {
      // The current catalog still resolves titles when legacy data is damaged.
    }
  }

  Future<void> _persistHydrated() {
    if (_seriesWriteQueued) return _cacheWrites;
    _seriesWriteQueued = true;
    final generation = _cacheGeneration;
    return _writeCache(() async {
      if (generation != _cacheGeneration) return;
      _seriesWriteQueued = false;
      final snapshot = [
        for (final entry in _hydrated.entries)
          CachedSeries(
            drama: entry.value,
            savedAt: _hydratedAt[entry.key] ?? 0,
            comic: publishers[entry.key] == Publisher.comic,
          ),
      ];
      await disk.setString(seriesCacheKey, encodeSeriesCache(snapshot));
    }).catchError((Object _) {});
  }

  Future<void> _writeCache(Future<void> Function() write) {
    final operation = _cacheWrites.then((_) => write());
    _cacheWrites = operation.catchError((Object _) {});
    return operation;
  }

  Future<bool> clearExpiredCache({DateTime? now}) async {
    final generation = _cacheGeneration;
    final checkedAt = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final saved = await disk.getString(_lastCacheClearKey);
    if (generation != _cacheGeneration) return false;
    final last = int.tryParse(saved ?? '');
    if (saved == null) {
      await _writeCache(() async {
        if (generation == _cacheGeneration &&
            await disk.getString(_lastCacheClearKey) == null) {
          await disk.setString(_lastCacheClearKey, '$checkedAt');
        }
      });
    } else if (last == null ||
        last < 0 ||
        last > checkedAt ||
        checkedAt - last >= cacheLifetime.inMilliseconds) {
      await clearCache(now: now);
      return true;
    }
    return false;
  }

  Future<void> clearCache({DateTime? now}) =>
      _clearingCache ??= Future<void>.microtask(
        () => _clearCache(now ?? DateTime.now()),
      ).whenComplete(() => _clearingCache = null);

  Future<void> _clearCache(DateTime now) async {
    // Requests already in flight may finish for their caller, but may not
    // repopulate this cache or remove a newer request for the same title.
    _cacheGeneration++;
    _seriesWriteQueued = false;
    _refreshingCharts = null;
    _seriesRequests.clear();
    _searchRequests.clear();
    _castRequests.clear();
    _detailRequests.clear();
    final savedTitles = _persistHistoryTitles();
    final removal = _writeCache(() async {
      await savedTitles;
      await Future.wait([
        disk.remove(seriesCacheKey),
        disk.remove(_discoveryKey),
      ]);
      await disk.setString(_lastCacheClearKey, '${now.millisecondsSinceEpoch}');
    });
    final retained = {...favorites.value, ...latestByDrama.keys};
    final kept = {
      for (final id in retained)
        if (byId[id] case final drama? when !_bundledTitles.containsKey(id))
          id: _titleMetadata(drama, episodeId: latestByDrama[id]?.episode),
    };
    if (_bundledTitles.isNotEmpty) {
      byId = {..._bundledTitles, ...kept};
      publishers = {for (final id in byId.keys) id: ?publishers[id]};
      dramas = [for (final drama in dramas) _bundledTitles[drama.id]!];
      downloadCatalog = List.of(_bundledDownloads);
    }
    _online.removeWhere((id, _) => !favorites.value.contains(id));
    _hydrated.clear();
    _hydratedAt.clear();
    _descriptions = const {};
    _popular = const {};
    _featured.clear();
    chartsUpdated = null;
    trimMemory();
    _catalogChanges.value++;
    notifyListeners();
    await removal;
  }

  static Drama _titleMetadata(Drama drama, {String? episodeId}) => Drama(
    id: drama.id,
    title: drama.title,
    tags: drama.tags,
    cover: drama.cover,
    seriesGroup: drama.seriesGroup,
    seasonNumber: drama.seasonNumber,
    episodeCount: drama.episodeCount,
    publishedIds: episodeId == null ? const [] : [episodeId],
    episodes: const [],
  );

  Future<void> _restoreHistoryTitles() async {
    try {
      final stored = await disk.getString(_historyTitlesKey);
      if (stored == null) return;
      final metadata = decodeSeriesCache(stored, maxEntries: _historyLimit);
      _savedHistoryTitles = stored;
      for (final entry in metadata) {
        final id = entry.drama.id;
        if (!latestByDrama.containsKey(id) || byId.containsKey(id)) continue;
        byId[id] = _titleMetadata(
          entry.drama,
          episodeId: latestByDrama[id]?.episode,
        );
        publishers[id] = entry.comic ? Publisher.comic : Publisher.hongguo;
      }
    } catch (_) {
      // The viewing log is readable independently of its optional title data.
    }
  }

  Future<void> _persistHistoryTitles() {
    final snapshot = encodeSeriesCache([
      for (final progress in latestByDrama.values)
        if (byId[progress.drama] case final title?
            when !_bundledTitles.containsKey(progress.drama))
          CachedSeries(
            drama: _titleMetadata(title, episodeId: progress.episode),
            savedAt: progress.updated,
            comic: publishers[title.id] == Publisher.comic,
          ),
    ], maxEntries: _historyLimit);
    final operation = _historyTitleWrites.then((_) async {
      if (snapshot == _savedHistoryTitles) return;
      if (snapshot == _emptyHistoryTitles) {
        await disk.remove(_historyTitlesKey);
      } else {
        await disk.setString(_historyTitlesKey, snapshot);
      }
      _savedHistoryTitles = snapshot;
    });
    _historyTitleWrites = operation.catchError((Object _) {});
    return operation;
  }

  static final _emptyHistoryTitles = encodeSeriesCache(const []);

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

  Progress? latestPlayable(Drama drama) => drama.latestPlayable(history);

  List<Drama> seasonsFor(Drama drama) {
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
      final index = drama.episodeIndex(last.episode);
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

  StartupRecommendations startupRecommendations() {
    final recommendations = StartupRecommendations(
      catalog: catalog,
      editions: editionsFor,
      isComic: (title) => publishers[title.id] == Publisher.comic,
      titleById: (id) => byId[catalogId(id)],
      history: history,
      favorites: favorites.value,
      popularRank: _popular,
      now: _clock().millisecondsSinceEpoch ~/ 1000,
      random: _random,
      previousSeries: _lastStartupSeries,
      skips: _recommendationSkips,
    );
    if (recommendations.first case final choice?) {
      final series = ViewingInterests.seriesKey(
        byId[catalogId(choice.season.id)] ?? choice.season,
      );
      _lastStartupSeries = series;
      _startupWrites = _startupWrites
          .then((_) => disk.setString(_lastStartupSeriesKey, series))
          .catchError((Object _) {});
    }
    return recommendations;
  }

  Future<List<Drama>> ranked({
    Publisher? publisher,
    bool refresh = false,
  }) async {
    final now = _clock();
    final day = recommendationDay(now);
    if (day != _discoveryDay) {
      _discoveryDay = day;
      _refreshSeed = 0;
      _featured.clear();
    }
    if (refresh) _refreshSeed = _random.nextInt(0x7fffffff);
    final titles = catalog;
    final ordered = _rank(
      publisher == null
          ? titles
          : titles.where((d) => publishers[d.id] == publisher).toList(),
      mixChannels: publisher == null,
      previousLead: refresh ? _featured[publisher] : null,
      now: now,
    );
    if (ordered.isNotEmpty) _featured[publisher] = ordered.first.id;
    return ordered;
  }

  List<Drama> _rank(
    List<Drama> candidates, {
    bool mixChannels = false,
    String? previousLead,
    DateTime? now,
  }) {
    if (candidates.length < 2) return candidates;
    final time = now ?? _clock();
    final seed = (recommendationDay(time) * 104729 ^ _refreshSeed) & 0x7fffffff;
    final interests = ViewingInterests(
      candidates: candidates,
      titleById: (id) => byId[catalogId(id)],
      history: history,
      favorites: favorites.value,
      now: time.millisecondsSinceEpoch ~/ 1000,
      skips: _recommendationSkips,
    );
    final previous = byId[previousLead];
    final ordered = rankRecommendations<Drama>(
      candidates.map((title) {
        final available = title.coverage.hasMedia;
        final rank = _popular[title.id];
        return (
          title: title,
          item: title,
          tier: kIsWeb && !available ? 0 : 1,
          prior:
              (available ? .25 : 0) +
              (rank == null ? 0 : .55 / (1 + rank / 12)),
        );
      }),
      interests,
      Random(seed),
      mixComics: mixChannels
          ? (d) => publishers[d.id] == Publisher.comic
          : null,
      previousSeries: previous == null
          ? null
          : ViewingInterests.seriesKey(previous),
    );
    return [for (final item in ordered) item.item];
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
    final ranked = _rank(pool.values.toList());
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
        await _persistHistoryTitles();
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

  Future<void> _restoreRecommendationSkips() async {
    await _skipWrites;
    _recommendationSkips.clear();
    try {
      final stored = await disk.getString(_recommendationSkipsKey);
      if (stored == null || stored.length > 24 << 10) return;
      final items = jsonDecode(stored);
      if (items is! Map<String, dynamic> ||
          items.length > _maxRecommendationSkips) {
        return;
      }
      final now = _clock().millisecondsSinceEpoch ~/ 1000;
      for (final MapEntry(:key, :value) in items.entries) {
        if (key.isNotEmpty &&
            key.length <= 128 &&
            value is int &&
            value > now - ViewingInterests.skipRetention.inSeconds &&
            value <= now) {
          _recommendationSkips[key] = value;
        }
      }
    } catch (_) {
      // Viewing history and favorites can still drive recommendations.
    }
  }

  Future<void> recordRecommendationSkip(Drama drama) async {
    if (historyDamaged) return;
    final id = catalogId(drama.id);
    if (id.isEmpty || id.length > 128) return;
    final now = _clock().millisecondsSinceEpoch ~/ 1000;
    _recommendationSkips.removeWhere(
      (key, at) =>
          key == id ||
          at <= now - ViewingInterests.skipRetention.inSeconds ||
          at > now,
    );
    _recommendationSkips[id] = now;
    if (_recommendationSkips.length > _maxRecommendationSkips) {
      _recommendationSkips.remove(_recommendationSkips.keys.first);
    }
    await _persistRecommendationSkips();
  }

  Future<void> _persistRecommendationSkips() {
    final payload = jsonEncode(_recommendationSkips);
    return _skipWrites = _skipWrites
        .then((_) => disk.setString(_recommendationSkipsKey, payload))
        .catchError((Object _) {});
  }

  void record(Progress entry) {
    if (historyDamaged) return;
    if (entry.watchedMs >= min(10000, entry.durationMs * .6) &&
        _recommendationSkips.remove(catalogId(entry.drama)) != null) {
      unawaited(_persistRecommendationSkips());
    }
    history = [entry]
        .followedBy(
          history.where(
            (p) => p.drama != entry.drama || p.episode != entry.episode,
          ),
        )
        .take(_historyLimit);
    scheduleMicrotask(notifyListeners);
    unawaited(_persist());
  }

  Future<void> clearHistory() async {
    history = [];
    historyDamaged = false;
    final hadSkips = _recommendationSkips.isNotEmpty;
    _recommendationSkips.clear();
    notifyListeners();
    await Future.wait([
      _persist(),
      if (hadSkips) _persistRecommendationSkips(),
    ]);
  }

  /// Drops reconstructible caches when the platform reports memory pressure.
  void trimMemory() {
    hongguoPublicPages.clear();
    _cast.clear();
    _details.clear();
    _searchCache.clear();
    _seasonLists.clear();
  }
}
