import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' as rendering show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'catalog_backdrop.dart';
import 'catalog_resume.dart';
import 'design.dart';
import 'drama_shelf.dart';
import 'episode_media.dart';
import 'episode_picker.dart';
import 'expressive_activity.dart';
import 'handoff_sheet.dart';
import 'hongguo_session.dart';
import 'library.dart';
import 'offline.dart';
import 'playback.dart';
import 'playback_handoff.dart';
import 'playback_window.dart';
import 'player_sheet.dart';
import 'playback_feedback.dart';
import 'preferences.dart';
import 'recommendation_rank.dart';
import 'src/rust/api/library.dart';
import 'src/rust/api/theater.dart';
import 'startup_recommendations.dart';
import 'theater_navigation.dart';

class PlaybackStartup extends StatelessWidget {
  const PlaybackStartup({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: colors.surface,
      body: Center(
        child: Semantics(
          container: true,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DecoratedBox(
                decoration: ShapeDecoration(
                  color: colors.primaryContainer,
                  shape: MaterialShapeBorder(
                    shape: MaterialShapes.cookie12Sided,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Image.asset(
                    'assets/brand/sableen.png',
                    width: 72,
                    height: 72,
                    excludeFromSemantics: true,
                  ),
                ),
              ),
              const SizedBox(height: 20),
              ExpressiveActivity(
                label: context.tr('正在准备播放', '正在準備播放', 'Preparing playback'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _Filter {
  recommended(null),
  live(Publisher.hongguo),
  comic(Publisher.comic);

  const _Filter(this.publisher);
  final Publisher? publisher;
}

class Home extends StatefulWidget {
  const Home({
    super.key,
    required this.library,
    required this.preferences,
    this.autoPlayRecommendations = false,
    this.handoffs,
  });
  final Library library;
  final Preferences preferences;
  final bool autoPlayRecommendations;
  final ValueListenable<PlaybackHandoff?>? handoffs;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  int tab = 0;
  _Filter filter = _Filter.recommended;
  bool get onlyFavorites => tab == 2;
  final search = TextEditingController();
  String query = '';
  List<Drama>? searchResults;
  bool searchLoading = false;
  bool searchFailed = false;
  int _searchGeneration = 0;
  Timer? searchTimer;
  Timer? _dailyTimer;
  late int _recommendationDay;
  Future<List<Drama>>? ranked;
  bool enteringTheater = false;
  final _refreshing = ValueNotifier(false);
  final _pull = ValueNotifier<RefreshIndicatorStatus?>(null);
  late final _refreshVisuals = Listenable.merge([_refreshing, _pull]);
  late final _favoriteCatalog = Listenable.merge([
    library.favorites,
    library.catalogChanges,
  ]);
  Future<void>? _refreshTask;
  late int _cacheGeneration;
  bool _manualRefresh = false;
  final _catalogScroll = ScrollController();
  late bool _startupPending = widget.autoPlayRecommendations;
  late bool _showStartup = widget.autoPlayRecommendations;
  int _handoffRevision = 0;
  ({EpisodeChoice choice, int positionMs})? _pendingHandoff;
  Library get library => widget.library;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _cacheGeneration = library.cacheGeneration;
    final now = DateTime.now();
    _recommendationDay = recommendationDay(now);
    _scheduleDailyRecommendations(now);
    library.catalogChanges.addListener(_onCacheCleared);
    if (!_showStartup) ranked = library.ranked();
    unawaited(_refreshCharts());
    widget.handoffs?.addListener(_incomingHandoff);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.handoffs?.value != null) {
        _incomingHandoff();
      } else {
        unawaited(_openStartup());
      }
    });
  }

  void _scheduleDailyRecommendations(DateTime now) {
    _dailyTimer?.cancel();
    final midnight = DateTime(now.year, now.month, now.day + 1);
    _dailyTimer = Timer(midnight.difference(now), _refreshDailyRecommendations);
  }

  void _refreshDailyRecommendations() {
    if (!mounted) return;
    final now = DateTime.now();
    final day = recommendationDay(now);
    if (day != _recommendationDay) {
      _recommendationDay = day;
      if (!_showStartup) {
        setState(() {
          ranked = library.ranked(publisher: filter.publisher);
        });
      }
    }
    _scheduleDailyRecommendations(now);
  }

  void _onCacheCleared() {
    if (_cacheGeneration == library.cacheGeneration) return;
    _cacheGeneration = library.cacheGeneration;
    _searchGeneration++;
    searchTimer?.cancel();
    setState(() {
      ranked = library.ranked(publisher: filter.publisher);
      searchResults = query.isEmpty ? null : library.localSearch(query);
      searchLoading = searchFailed = false;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        state != AppLifecycleState.inactive) {
      return;
    }
    if (state == AppLifecycleState.resumed) _refreshDailyRecommendations();
    unawaited(_playPendingHandoff());
    unawaited(_openStartup());
  }

  bool get _canOpenRecommendations {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return !enteringTheater &&
        tab == 0 &&
        ModalRoute.isCurrentOf(context) != false &&
        (lifecycle == null ||
            lifecycle == AppLifecycleState.resumed ||
            lifecycle == AppLifecycleState.inactive);
  }

  Future<void> _openStartup() async {
    if (_startupPending) await _playRecommendations(startup: true);
  }

  Future<void> _playRecommendations({bool startup = false}) async {
    if (!_canOpenRecommendations) return;
    _startupPending = false;
    final recommendations = library.startupRecommendations();
    final first = recommendations.first;
    if (first == null) {
      _showCatalog();
      if (!startup) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('暂无可播放的推荐', '暫無可播放的推薦', 'No playable recommendations'),
            ),
          ),
        );
      }
      return;
    }
    await _openResolved(first, positionMs: 0, recommendations: recommendations);
  }

  void _showCatalog() {
    if (!mounted || !_showStartup) return;
    setState(() {
      _showStartup = false;
      ranked = library.ranked();
    });
  }

  void _incomingHandoff() {
    final incoming = widget.handoffs?.value;
    if (incoming != null) unawaited(_prepareHandoff(incoming));
  }

  Future<void> _receiveHandoff() async {
    _startupPending = false;
    final handoff = await showHandoffReceiver(context);
    if (mounted && handoff != null) await _prepareHandoff(handoff);
  }

  Future<void> _prepareHandoff(PlaybackHandoff handoff) async {
    _startupPending = false;
    final revision = ++_handoffRevision;
    _pendingHandoff = null;
    EpisodeChoice? choice;
    try {
      choice = await library.resolveHandoff(handoff);
    } catch (_) {
      // An unavailable source leaves the current viewing session intact.
    }
    if (!mounted || revision != _handoffRevision) return;
    if (choice == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              '此设备暂时无法播放接力中的版本或剧集。',
              '此裝置暫時無法播放接力中的版本或劇集。',
              'This device cannot currently play the shared edition or episode.',
            ),
          ),
        ),
      );
      if (_showStartup && !enteringTheater) {
        _startupPending = true;
        await _openStartup();
      }
      return;
    }
    _pendingHandoff = (choice: choice, positionMs: handoff.positionMs);
    final home = ModalRoute.of(context);
    if (home != null && !home.isCurrent) {
      Navigator.of(context).popUntil((route) => route == home);
    }
    await _playPendingHandoff();
  }

  Future<void> _playPendingHandoff() async {
    final pending = _pendingHandoff;
    if (!mounted || enteringTheater || pending == null) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.detached) {
      return;
    }
    _pendingHandoff = null;
    await _openResolved(pending.choice, positionMs: pending.positionMs);
  }

  Future<void> _openResolved(
    EpisodeChoice choice, {
    required int positionMs,
    StartupRecommendations? recommendations,
  }) async {
    enteringTheater = true;
    try {
      await _pushTheater(
        choice.season,
        choice.index,
        resumeMs: positionMs,
        recommendations: recommendations,
      );
    } finally {
      _finishedWatching();
    }
  }

  void _scrollCatalogToTop() {
    final controller = _catalogScroll;
    if (!controller.hasClients || controller.position.pixels <= 0) return;
    if (TheaterMotion.reduced(context)) {
      controller.jumpTo(0);
      return;
    }
    unawaited(
      controller.animateTo(
        0,
        duration: Durations.long2,
        curve: Easing.emphasizedDecelerate,
      ),
    );
  }

  void _selectTab(int index) {
    if (index == tab) {
      if (index == 0 && _catalogScroll.hasClients) {
        final position = _catalogScroll.position;
        if (position.pixels > position.minScrollExtent + .5) {
          _scrollCatalogToTop();
        } else if (query.isEmpty) {
          unawaited(_refreshCharts(manual: true));
        }
      }
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => tab = index);
  }

  @override
  void dispose() {
    _dailyTimer?.cancel();
    library.catalogChanges.removeListener(_onCacheCleared);
    searchTimer?.cancel();
    _catalogScroll.dispose();
    _refreshing.dispose();
    _pull.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.handoffs?.removeListener(_incomingHandoff);
    search.dispose();
    super.dispose();
  }

  void _setFilter(_Filter value) => setState(() {
    filter = value;
    ranked = library.ranked(publisher: value.publisher);
  });

  Future<void> _changeSearches(
    SearchHistoryAction action, [
    String text = '',
  ]) async {
    try {
      await library.changeSearches(action, text);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr('搜索记录未能保存', '搜尋紀錄未能儲存', 'Could not save search history'),
          ),
        ),
      );
    }
  }

  void _searchChanged(String value) {
    final keyword = value.trim();
    searchTimer?.cancel();
    final generation = ++_searchGeneration;
    setState(() {
      query = keyword.toLowerCase();
      searchFailed = false;
      if (keyword.isEmpty) {
        searchResults = null;
        searchLoading = false;
      } else {
        searchResults = library.localSearch(keyword);
        searchLoading = keyword.runes.length >= 2;
      }
    });
    if (keyword.runes.length >= 2) {
      searchTimer = Timer(
        const Duration(milliseconds: 260),
        () => unawaited(_runSearch(keyword, generation)),
      );
    }
  }

  Future<void> _runSearch(String keyword, int generation) async {
    try {
      final results = await library.searchOnline(keyword);
      if (!mounted ||
          generation != _searchGeneration ||
          query != keyword.toLowerCase()) {
        return;
      }
      setState(() {
        searchResults = results;
        searchLoading = false;
        searchFailed = false;
      });
    } catch (_) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        searchLoading = false;
        searchFailed = true;
      });
    }
  }

  void _submitSearch(String value) {
    final keyword = value.trim();
    search.text = keyword;
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_changeSearches(SearchHistoryAction.add, keyword));
    searchTimer?.cancel();
    final generation = ++_searchGeneration;
    setState(() {
      query = keyword.toLowerCase();
      searchFailed = false;
      searchResults = keyword.isEmpty ? null : library.localSearch(keyword);
      searchLoading = keyword.isNotEmpty;
    });
    if (keyword.isNotEmpty) unawaited(_runSearch(keyword, generation));
  }

  void _clearSearch() {
    searchTimer?.cancel();
    _searchGeneration++;
    search.clear();
    setState(() {
      query = '';
      searchResults = null;
      searchLoading = false;
      searchFailed = false;
    });
  }

  void _retrySearch() {
    final keyword = search.text.trim();
    if (keyword.isEmpty) return;
    final generation = ++_searchGeneration;
    setState(() {
      searchLoading = true;
      searchFailed = false;
    });
    unawaited(_runSearch(keyword, generation));
  }

  Future<void> _showSearches() async {
    final selected = await showDialog<String>(
      context: context,
      animationStyle: TheaterMotion.panel(context),
      builder: (context) => ValueListenableBuilder<List<String>>(
        valueListenable: library.recentSearches,
        builder: (context, items, _) => AlertDialog(
          title: Text(context.tr('最近搜索', '最近搜尋', 'Recent searches')),
          content: items.isEmpty
              ? Text(context.tr('还没有搜索记录', '還沒有搜尋紀錄', 'No recent searches'))
              : SizedBox(
                  width: 360,
                  height: 320,
                  child: ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (context, i) => ListTile(
                      title: Text(items[i]),
                      onTap: () => Navigator.pop(context, items[i]),
                      trailing: IconButton(
                        tooltip: context.tr(
                          '删除 ${items[i]}',
                          '刪除 ${items[i]}',
                          'Remove ${items[i]}',
                        ),
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => _changeSearches(
                          SearchHistoryAction.remove,
                          items[i],
                        ),
                      ),
                    ),
                  ),
                ),
          actions: [
            if (items.isNotEmpty)
              TextButton(
                onPressed: () => _changeSearches(SearchHistoryAction.clear),
                child: Text(context.tr('清空', '清空', 'Clear')),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('关闭', '關閉', 'Close')),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) _submitSearch(selected);
  }

  Future<void> _refreshCharts({bool manual = false}) {
    _manualRefresh |= manual;
    return _refreshTask ??= _runRefresh().whenComplete(
      () => _refreshTask = null,
    );
  }

  Future<void> _runRefresh() async {
    _refreshing.value = true;
    final success = await library.refreshCharts();
    if (!mounted) return;
    final manual = _manualRefresh;
    _manualRefresh = false;
    if (success || manual) {
      setState(() {
        ranked = library.ranked(publisher: filter.publisher, refresh: manual);
      });
    }
    _refreshing.value = false;
    if (manual && !success && tab == 0) {
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(
            16,
            0,
            16,
            TheaterNavigation.contentInset(context) + 8,
          ),
          content: Text(
            context.tr(
              '已用本机片库刷新',
              '已用本機片庫重新整理',
              'Refreshed from the local library',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _showDownloads() async {
    final choice = await showDownloadLibrary(context, library.downloadCatalog);
    if (!mounted || choice == null) return;
    final (drama, episode) = choice;
    await _watch(library.byId[drama.id] ?? drama, null, episode, true);
  }

  Future<void> _watch(
    Drama drama,
    ImageProvider? poster, [
    Episode? selected,
    bool preferOffline = false,
  ]) async {
    if (enteringTheater) return;
    _startupPending = false;
    enteringTheater = true;
    try {
      if (!preferOffline) drama = library.byId[drama.id] ?? drama;
      final last = library.latestPlayable(drama);
      var episode =
          drama.startingIndex(selectedId: selected?.id, last: last) ??
          (selected == null ? drama.firstHongguoPublicVideo : null);
      final requested = drama;
      final refreshEpisodes =
          !preferOffline &&
          library.canLoadEpisodes(requested) &&
          library.shouldRefreshSeries(requested.id);
      final needsEpisodes = episode == null && refreshEpisodes;
      final needsContinuation =
          selected == null &&
          episode != null &&
          last?.completed == true &&
          drama.endsSeasonAt(episode) &&
          drama.episodes[episode].id == last?.episode &&
          !drama.episodes[episode].replacesShorterCut(last!);
      if (!preferOffline && (needsEpisodes || needsContinuation)) {
        await _pushTheater(
          drama,
          null,
          file: selected,
          poster: poster,
          resolveDrama: () => needsEpisodes
              ? library.loadForPlayback(drama, selectedId: selected?.id)
              : library.resumeSeason(drama),
        );
        return;
      }
      if (episode == null) {
        final choice = await _pickEpisode(context, drama);
        if (!mounted || choice == null) return;
        if (drama.id != choice.season.id) poster = null;
        drama = choice.season;
        episode = choice.index;
        selected = drama.episodes[episode];
      }
      await _pushTheater(
        drama,
        episode,
        file: preferOffline ? selected : null,
        poster: poster,
        preferOffline: preferOffline,
      );
      if (mounted &&
          refreshEpisodes &&
          requested.fullEpisodes.isEmpty &&
          requested.firstHongguoPublicVideo == null &&
          library.shouldRefreshSeries(requested.id)) {
        library.loadSeries(requested).ignore();
      }
    } finally {
      _finishedWatching();
    }
  }

  Future<EpisodeChoice?> _pickEpisode(BuildContext context, Drama drama) =>
      showPlayerSheet<EpisodeChoice>(
        context: context,
        rotated: false,
        sidePanel: true,
        builder: (_) => _episodePicker(drama),
      );

  EpisodePicker _episodePicker(
    Drama drama, {
    ValueChanged<EpisodeChoice>? onSelected,
  }) => EpisodePicker(
    drama: drama,
    seasons: library.seasonsFor(drama),
    editionsFor: library.editionsFor,
    history: library.history,
    descriptionFor: library.descriptionFor,
    castFor: library.castFor,
    onSelected: onSelected,
  );

  void _finishedWatching() {
    enteringTheater = false;
    if (!mounted) return;
    if (_pendingHandoff != null) {
      unawaited(_playPendingHandoff());
    } else if (tab == 0 || onlyFavorites) {
      // Keep the current ranking and scroll position; update progress only.
      setState(() {});
    }
  }

  Future<void> _pushTheater(
    Drama drama,
    int? index, {
    Episode? file,
    ImageProvider? poster,
    bool preferOffline = false,
    int? resumeMs,
    StartupRecommendations? recommendations,
    Future<Drama> Function()? resolveDrama,
  }) async {
    if (_pendingHandoff != null) return;
    final direct = _showStartup;
    final enteringFullscreen = kIsWeb ? null : _nativeFullscreen(true);
    try {
      if (kIsWeb && resumeMs == null) setTheaterFullscreen(true).ignore();
      if (!mounted || _pendingHandoff != null) return;
      Future<Drama>? lookup;
      EpisodeChoice? chosen;

      Widget buildTheater(BuildContext context) {
        final theme = Theme.of(context);
        Widget playback(Drama title, int episode, {Episode? override}) =>
            Theater(
              library: library,
              drama: title,
              initial: episode,
              initialFile: override,
              initialPositionMs: resumeMs,
              recommendations: recommendations,
              onReceiveHandoff: _prepareHandoff,
              preferOffline: preferOffline,
              poster: drama.id == title.id ? poster : null,
              allowSmallWindow: widget.preferences.allowSmallWindow,
              preferences: widget.preferences,
            );
        return Theme(
          data: theme.brightness == Brightness.dark
              ? theme
              : theaterTheme(
                  Brightness.dark,
                  null,
                  Palette.monet,
                  seed: theme.colorScheme.primary,
                ),
          child: index != null
              ? playback(drama, index, override: file)
              : StatefulBuilder(
                  builder: (context, setRouteState) => FutureBuilder<Drama>(
                    future: lookup ??= resolveDrama!(),
                    builder: (context, snapshot) {
                      final title = snapshot.data ?? drama;
                      if (snapshot.connectionState == ConnectionState.done) {
                        final next =
                            chosen?.index ??
                            title.startingIndex(
                              selectedId: file?.id,
                              last: library.latestPlayable(title),
                            ) ??
                            (file == null
                                ? title.firstHongguoPublicVideo
                                : null);
                        if (next != null) {
                          return playback(chosen?.season ?? title, next);
                        }
                      }
                      final loading =
                          snapshot.connectionState != ConnectionState.done;
                      // A history-only title can retain one ID without having
                      // a list of episodes that can actually be selected.
                      final hasEpisodes = title.episodes.isNotEmpty;
                      final limit = snapshot.hasError
                          ? hongguoBackoff(snapshot.error!)?.cause
                          : null;
                      // Create the new Future when the builder can subscribe to
                      // it, including when the retry immediately fails again.
                      void retry() => setRouteState(() => lookup = null);
                      return Scaffold(
                        appBar: AppBar(
                          title: loading || !hasEpisodes
                              ? Text(title.title)
                              : null,
                          actions: [
                            if (!loading && hasEpisodes && snapshot.hasError)
                              IconButton(
                                onPressed: retry,
                                icon: const Icon(Icons.refresh_rounded),
                                tooltip: context.tr('重试', '重試', 'Retry'),
                              ),
                          ],
                        ),
                        body: loading
                            ? PlaybackWait(
                                label: context.tr(
                                  '正在加载分集',
                                  '正在載入分集',
                                  'Loading episodes',
                                ),
                                poster: poster,
                                showPosterImmediately: true,
                              )
                            : hasEpisodes
                            ? _episodePicker(
                                title,
                                onSelected: (choice) =>
                                    setRouteState(() => chosen = choice),
                              )
                            : PlaybackFailure(
                                issue: limit == HongguoBackoff.rateLimited
                                    ? PlaybackIssue.limited
                                    : null,
                                retry: retry,
                                retryLabel: context.tr(
                                  '分集加载失败，重试',
                                  '分集載入失敗，重試',
                                  'Could not load episodes. Retry.',
                                ),
                                details: library.canLoadEpisodes(title)
                                    ? title.hongguoDetails
                                    : null,
                              ),
                      );
                    },
                  ),
                ),
        );
      }

      final route = direct
          ? PageRouteBuilder<void>(
              pageBuilder: (context, _, _) => buildTheater(context),
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
            )
          : MaterialPageRoute<void>(builder: buildTheater);
      final popped = Navigator.of(context).push(route);
      if (direct) {
        // Mount the catalog once the opaque player has drawn its first frame.
        WidgetsBinding.instance.addPostFrameCallback((_) => _showCatalog());
      }
      await popped;
      await route.completed;
    } finally {
      if (kIsWeb) {
        setTheaterFullscreen(false).ignore();
      } else {
        await enteringFullscreen;
        await _nativeFullscreen(false);
      }
    }
  }

  Future<void> _nativeFullscreen(bool enabled) async {
    try {
      await setTheaterFullscreen(enabled);
    } on PlatformException {
      // Playback can proceed in the current window mode.
    }
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      animationStyle: TheaterMotion.panel(context),
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('清空观看历史？', '清空觀看歷史？', 'Clear watch history?')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('取消', '取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('清空', '清空', 'Clear')),
          ),
        ],
      ),
    );
    if (ok == true) {
      await library.clearHistory();
      if (mounted) _setFilter(filter);
    }
  }

  List<Drama> _results(Iterable<Drama> titles) => titles
      .where((d) {
        final origin = library.publishers[d.id];
        if (filter == _Filter.live && origin != Publisher.hongguo ||
            filter == _Filter.comic && origin != Publisher.comic) {
          return false;
        }
        return !onlyFavorites || library.favorites.value.contains(d.id);
      })
      .toList(growable: false);

  Widget _channelControls(BuildContext context) {
    final labels = [
      context.tr('猜你喜欢', '猜你喜歡', 'For you'),
      context.tr('红果短剧', '紅果短劇', 'Hongguo Dramas'),
      context.tr('红果漫剧', '紅果漫劇', 'Hongguo Comics'),
    ];
    final playLabel = widget.autoPlayRecommendations && !onlyFavorites
        ? context.tr('播放推荐', '播放推薦', 'Play picks')
        : null;
    const gap = 8.0;
    const playIconSize = 16.0;
    const playIconGap = 6.0;
    final baseStyle = Theme.of(context).textTheme.labelLarge!;
    final labelStyle = baseStyle.copyWith(fontWeight: FontWeight.w500);
    final playStyle = baseStyle.copyWith(fontWeight: FontWeight.w600);
    final measure = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.localeOf(context),
      maxLines: 1,
    );

    double textWidth(String label, TextStyle style) {
      measure.text = TextSpan(text: label, style: style);
      measure.layout();
      return measure.width.ceilToDouble() + 2;
    }

    final segmentContentWidth = labels
        .map((label) => textWidth(label, labelStyle))
        .reduce(math.max);
    final playContentWidth = playLabel == null
        ? 0.0
        : textWidth(playLabel, playStyle) + playIconSize + playIconGap;
    measure.dispose();

    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth =
            segmentContentWidth * labels.length +
            (playLabel == null ? 0 : playContentWidth + gap);
        final controls = labels.length + (playLabel == null ? 0 : 1);
        final padding = ((constraints.maxWidth - contentWidth) / (2 * controls))
            .clamp(2.0, 8.0);
        final segmentWidth = math.max(48.0, segmentContentWidth + 2 * padding);

        // Keep a single row at larger text scales, with room to scroll when needed.
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          primary: false,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: gap,
            children: [
              if (playLabel != null)
                SizedBox(
                  width: math.max(64.0, playContentWidth + 2 * padding),
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(64, 40),
                      padding: EdgeInsets.symmetric(horizontal: padding),
                      tapTargetSize: MaterialTapTargetSize.padded,
                      textStyle: playStyle,
                    ),
                    onPressed: () => unawaited(_playRecommendations()),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: playIconGap,
                      children: [
                        const Icon(
                          Icons.play_arrow_rounded,
                          size: playIconSize,
                        ),
                        Text(playLabel, maxLines: 1, softWrap: false),
                      ],
                    ),
                  ),
                ),
              SizedBox(
                width: segmentWidth * labels.length,
                child: SegmentedButton<_Filter>(
                  expandedInsets: EdgeInsets.zero,
                  segments: [
                    for (final item in _Filter.values)
                      ButtonSegment(
                        value: item,
                        label: Text(
                          labels[item.index],
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                  ],
                  selected: {filter},
                  showSelectedIcon: false,
                  style: ButtonStyle(
                    textStyle: WidgetStatePropertyAll(labelStyle),
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: padding, vertical: 6),
                    ),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    animationDuration: TheaterMotion.duration(
                      context,
                      Durations.short4,
                    ),
                  ),
                  onSelectionChanged: (selected) {
                    selectionFeedback();
                    _setFilter(selected.single);
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _catalog(BuildContext context, {required bool history}) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    final wide = screenWidth >= 760;
    final insets = wide ? 36.0 : 16.0;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final reduced = TheaterMotion.reduced(context);
    final keyboardOpen =
        !history && MediaQuery.viewInsetsOf(context).bottom > 0;
    final searchField = SearchBar(
      controller: search,
      leading: const Icon(Icons.search_rounded),
      hintText: context.tr('搜索剧名或题材', '搜尋劇名或題材', 'Search titles or genres'),
      onChanged: _searchChanged,
      onSubmitted: _submitSearch,
      textInputAction: TextInputAction.search,
      trailing: [
        if (query.isNotEmpty)
          IconButton(
            tooltip: context.tr('清除搜索', '清除搜尋', 'Clear search'),
            icon: const Icon(Icons.close_rounded),
            onPressed: _clearSearch,
          ),
        IconButton(
          tooltip: context.tr('最近搜索', '最近搜尋', 'Recent searches'),
          icon: const Icon(Icons.manage_search_rounded),
          onPressed: _showSearches,
        ),
      ],
    );
    Widget shelf(List<Drama> items) =>
        !history && searchLoading && items.isEmpty
        ? const SliverToBoxAdapter()
        : DramaShelf(
            library: library,
            columns: widget.preferences.columns,
            titles: items,
            history: history,
            onOpen: (drama, poster, episode) {
              if (!history && query.isNotEmpty) {
                unawaited(
                  _changeSearches(SearchHistoryAction.add, search.text),
                );
              }
              unawaited(_watch(drama, poster, episode));
            },
            emptyText: history
                ? context.tr('还没有观看记录', '還沒有觀看紀錄', 'No watch history yet')
                : onlyFavorites
                ? context.tr('没有匹配的收藏', '沒有符合的收藏', 'No matching favorites')
                : query.isNotEmpty
                ? context.tr('没有找到相关剧目', '沒有找到相關劇目', 'No results found')
                : context.tr('没有匹配的剧目', '沒有符合的劇目', 'No matching series'),
          );
    final scroll = CustomScrollView(
      key: PageStorageKey(
        history
            ? 'history'
            : onlyFavorites
            ? 'favorites'
            : 'catalog',
      ),
      controller: history || onlyFavorites ? null : _catalogScroll,
      primary: false,
      physics: history || onlyFavorites
          ? null
          : const AlwaysScrollableScrollPhysics(),
      scrollCacheExtent: const rendering.ScrollCacheExtent.pixels(150),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            insets,
            wide ? 30 : 18,
            insets,
            wide ? 20 : 12,
          ),
          sliver: SliverToBoxAdapter(
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 4,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!history && !onlyFavorites) ...[
                      Image.asset(
                        'assets/brand/sableen.png',
                        width: 36,
                        height: 36,
                        excludeFromSemantics: true,
                      ),
                      const SizedBox(width: 12),
                    ],
                    Flexible(
                      child: Text(
                        history
                            ? context.tr('历史纪录', '歷史紀錄', 'History')
                            : onlyFavorites
                            ? context.tr('我的收藏', '我的收藏', 'Favorites')
                            : context.tr('剧场', '劇場', 'Theater'),
                        style: theme.textTheme.headlineLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: -.6,
                        ),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (wide && !history)
                      SizedBox(width: 300, child: searchField),
                    if (!history)
                      IconButton(
                        tooltip: context.tr(
                          '接力续看',
                          '接力續看',
                          'Continue on another device',
                        ),
                        icon: const Icon(Icons.qr_code_scanner_rounded),
                        onPressed: _receiveHandoff,
                      ),
                    if (!history)
                      IconButton(
                        tooltip: context.tr('下载', '下載', 'Download'),
                        icon: const Icon(Icons.download_rounded),
                        onPressed: _showDownloads,
                      ),
                    if (history &&
                        (library.history.isNotEmpty || library.historyDamaged))
                      IconButton(
                        tooltip: context.tr('清空历史', '清空歷史', 'Clear history'),
                        onPressed: _clear,
                        icon: const Icon(Icons.delete_outline),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (history && (library.historyDamaged || library.writeFailed))
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(insets),
              child: Text(
                library.historyDamaged
                    ? context.tr(
                        '记录无法读取，清空历史后可重新记录。',
                        '紀錄無法讀取，清空歷史後可重新記錄。',
                        'Could not read watch history. Clear it to start recording again.',
                      )
                    : context.tr(
                        '记录未能保存到设备。',
                        '紀錄未能儲存到裝置。',
                        'Could not save watch history to this device.',
                      ),
              ),
            ),
          ),
        if (!history)
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: insets),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!wide) ...[searchField, const SizedBox(height: 12)],
                  _channelControls(context),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 4,
                    child: searchLoading && reduced
                        ? Semantics(
                            liveRegion: true,
                            label: context.tr('正在搜索', '正在搜尋', 'Searching'),
                            child: ColoredBox(color: colors.secondaryContainer),
                          )
                        : searchLoading
                        ? LinearProgressIndicator(
                            minHeight: 3,
                            semanticsLabel: context.tr(
                              '正在搜索',
                              '正在搜尋',
                              'Searching',
                            ),
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
        if (!history && query.isNotEmpty && searchFailed)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr(
                        '在线搜索暂不可用，显示本机结果',
                        '線上搜尋暫不可用，顯示本機結果',
                        'Online search is unavailable. Showing local results.',
                      ),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _retrySearch,
                    child: Text(context.tr('重试', '重試', 'Retry')),
                  ),
                ],
              ),
            ),
          ),
        if (!history &&
            query.isEmpty &&
            !onlyFavorites &&
            filter == _Filter.recommended)
          SliverToBoxAdapter(
            child: CatalogResume(
              library: library,
              insets: EdgeInsets.fromLTRB(insets, 4, insets, 16),
              onOpen: (drama, episode) =>
                  unawaited(_watch(drama, null, episode)),
            ),
          ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            insets,
            0,
            insets,
            keyboardOpen ? 12 : TheaterNavigation.contentInset(context),
          ),
          sliver: history
              ? shelf([
                  for (final id in library.latestByDrama.keys)
                    ?library.byId[id],
                ])
              : query.isNotEmpty
              ? shelf(
                  _results([
                    for (final drama in searchResults ?? const <Drama>[])
                      library.byId[drama.id] ?? drama,
                  ]),
                )
              : !onlyFavorites
              ? FutureBuilder<List<Drama>>(
                  future: ranked,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return SliverToBoxAdapter(
                        child: Center(
                          child: TextButton(
                            onPressed: () => _setFilter(filter),
                            child: Text(
                              context.tr(
                                '重试推荐',
                                '重試推薦',
                                'Reload recommendations',
                              ),
                            ),
                          ),
                        ),
                      );
                    }
                    if (!snapshot.hasData) {
                      return SliverToBoxAdapter(
                        child: Center(
                          child: ExpressiveActivity(
                            label: context.tr(
                              '正在加载剧目',
                              '正在載入劇目',
                              'Loading series',
                            ),
                          ),
                        ),
                      );
                    }
                    return shelf(
                      _results(
                        snapshot.requireData.map(
                          (drama) => library.byId[drama.id] ?? drama,
                        ),
                      ),
                    );
                  },
                )
              : shelf(_results(library.catalog)),
        ),
      ],
    );
    if (history || onlyFavorites) return scroll;
    return Stack(
      fit: StackFit.expand,
      children: [
        RefreshIndicator.noSpinner(
          notificationPredicate: (notification) =>
              query.isEmpty && defaultScrollNotificationPredicate(notification),
          onStatusChange: (status) => _pull.value = status,
          onRefresh: () => _refreshCharts(manual: true),
          child: scroll,
        ),
        Positioned(
          left: 0,
          right: 0,
          top: 8,
          child: IgnorePointer(
            child: ListenableBuilder(
              listenable: _refreshVisuals,
              builder: (context, _) {
                final pull = _pull.value;
                if (!_refreshing.value &&
                    pull != RefreshIndicatorStatus.armed &&
                    pull != RefreshIndicatorStatus.snap) {
                  return const SizedBox.shrink();
                }
                return Center(
                  child: MotionIn(
                    from: const Offset(0, -10),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        color: colors.primaryContainer,
                        shape: MaterialShapeBorder(
                          shape: MaterialShapes.circle,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(9),
                        child: ExpressiveActivity(
                          label: context.tr(
                            '正在刷新剧场',
                            '正在重新整理劇場',
                            'Refreshing theater',
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => _showStartup
      ? const PlaybackStartup()
      : ListenableBuilder(
          listenable: widget.preferences,
          builder: (context, _) {
            final searchKeyboardOpen =
                (tab == 0 || onlyFavorites) &&
                MediaQuery.viewInsetsOf(context).bottom > 0;
            final page = switch (tab) {
              0 => ListenableBuilder(
                listenable: library.catalogChanges,
                builder: (context, _) => _catalog(context, history: false),
              ),
              1 => ListenableBuilder(
                listenable: library,
                builder: (context, _) => _catalog(context, history: true),
              ),
              2 => ListenableBuilder(
                listenable: _favoriteCatalog,
                builder: (context, _) => _catalog(context, history: false),
              ),
              _ => Settings(
                widget.preferences,
                bottomInset: TheaterNavigation.contentInset(context),
                onClearCache: library.clearCache,
              ),
            };
            return Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  CatalogBackdrop(palette: widget.preferences.palette),
                  SafeArea(
                    child: Stack(
                      children: [
                        Align(
                          alignment: Alignment.topCenter,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 1060),
                            child: MotionIn(
                              destination: tab,
                              from: const Offset(22, 8),
                              child: page,
                            ),
                          ),
                        ),
                        if (!searchKeyboardOpen)
                          Align(
                            alignment: Alignment.bottomCenter,
                            child: MotionIn(
                              from: const Offset(0, 12),
                              child: TheaterNavigation(
                                mode: widget.preferences.glass,
                                index: tab,
                                select: _selectTab,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
}
