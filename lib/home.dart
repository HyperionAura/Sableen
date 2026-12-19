import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' as rendering show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'catalog_resume.dart';
import 'design.dart';
import 'drama_shelf.dart';
import 'episode_media.dart';
import 'episode_picker.dart';
import 'handoff_sheet.dart';
import 'library.dart';
import 'offline.dart';
import 'playback.dart';
import 'playback_handoff.dart';
import 'playback_window.dart';
import 'player_sheet.dart';
import 'preferences.dart';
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
          label: context.zh('正在准备播放', '正在準備播放'),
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
              SizedBox(
                width: 96,
                height: 4,
                child: TheaterMotion.reduced(context)
                    ? null
                    : LinearProgressIndicator(
                        color: colors.primary,
                        backgroundColor: colors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(4),
                      ),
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
  bool onlyFavorites = false;
  final search = TextEditingController();
  String query = '';
  List<Drama>? searchResults;
  bool searchLoading = false;
  bool searchFailed = false;
  int _searchGeneration = 0;
  Timer? searchTimer;
  Future<List<Drama>>? ranked;
  bool enteringTheater = false;
  String? loadingSeries;
  bool refreshing = false;
  bool refreshFailed = false;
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

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        state != AppLifecycleState.inactive) {
      return;
    }
    unawaited(_playPendingHandoff());
    unawaited(_openStartup());
  }

  bool get _canOpenRecommendations {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return !enteringTheater &&
        tab == 0 &&
        ModalRoute.isCurrentOf(context) != false &&
        (lifecycle == AppLifecycleState.resumed ||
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
          SnackBar(content: Text(context.zh('暂无可播放的推荐', '暫無可播放的推薦'))),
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
            context.zh('此设备暂时无法播放接力中的版本或剧集。', '此裝置暫時無法播放接力中的版本或劇集。'),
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
      if (index == 0) _scrollCatalogToTop();
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => tab = index);
  }

  @override
  void dispose() {
    searchTimer?.cancel();
    _catalogScroll.dispose();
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
        SnackBar(content: Text(context.zh('搜索记录未能保存', '搜尋紀錄未能儲存'))),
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
          title: Text(context.zh('最近搜索', '最近搜尋')),
          content: items.isEmpty
              ? Text(context.zh('还没有搜索记录', '還沒有搜尋紀錄'))
              : SizedBox(
                  width: 360,
                  height: 320,
                  child: ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (context, i) => ListTile(
                      title: Text(items[i]),
                      onTap: () => Navigator.pop(context, items[i]),
                      trailing: IconButton(
                        tooltip: context.zh('删除 ${items[i]}', '刪除 ${items[i]}'),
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
                child: Text(context.zh('清空', '清空')),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.zh('关闭', '關閉')),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) _submitSearch(selected);
  }

  Future<void> _refreshCharts({bool manual = false}) async {
    if (refreshing) {
      if (manual) {
        setState(
          () => ranked = library.ranked(
            publisher: filter.publisher,
            refresh: true,
          ),
        );
      }
      return;
    }
    setState(() => refreshing = true);
    final success = await library.refreshCharts();
    if (!mounted) return;
    setState(() {
      refreshing = false;
      refreshFailed = !success;
      if (success || manual) {
        ranked = library.ranked(publisher: filter.publisher, refresh: manual);
      }
    });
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
      if (!preferOffline &&
          library.canLoadEpisodes(drama) &&
          drama.fullEpisodes.isEmpty &&
          library.shouldRefreshSeries(drama.id)) {
        final messenger = ScaffoldMessenger.of(context);
        setState(() => loadingSeries = drama.id);
        final keep = selected?.id;
        try {
          drama = await library.loadSeries(drama);
          if (!mounted) return;
          selected = keep == null
              ? null
              : drama.episodes
                    .where((episode) => episode.id == keep)
                    .firstOrNull;
        } catch (_) {
          if (!mounted) return;
          final cached = drama.episodes.any(
            (episode) =>
                episode.isFullLength ||
                episode.isPreview ||
                episode.playsHongguoApp,
          );
          if (!cached) {
            messenger.showSnackBar(
              SnackBar(
                content: Text(context.zh('暂时无法加载分集，请稍后重试', '暫時無法載入分集，請稍後重試')),
              ),
            );
            return;
          }
          messenger.showSnackBar(
            SnackBar(
              content: Text(context.zh('分集刷新失败，使用已缓存版本', '分集重新整理失敗，使用已快取版本')),
            ),
          );
        } finally {
          if (mounted) setState(() => loadingSeries = null);
        }
      }
      if (selected == null && !preferOffline) {
        final continuation = await library.resumeSeason(drama);
        if (!mounted) return;
        if (continuation.id != drama.id) poster = null;
        drama = continuation;
      }
      var episode = drama.startingIndex(
        selectedId: selected?.id,
        last: library.latestPlayable(drama),
      );
      if (episode == null) {
        final choice = await showPlayerSheet<EpisodeChoice>(
          context: context,
          rotated: false,
          sidePanel: true,
          builder: (_) => EpisodePicker(
            drama: drama,
            seasons: library.seasonsFor(drama),
            editionsFor: library.editionsFor,
            history: library.history,
            descriptionFor: library.descriptionFor,
            castFor: library.castFor,
          ),
        );
        if (!mounted || choice == null) return;
        if (drama.id != choice.season.id) poster = null;
        drama = choice.season;
        episode = choice.index;
        selected = drama.episodes[episode];
      }
      await _pushTheater(
        drama,
        episode,
        file: selected,
        poster: poster,
        preferOffline: preferOffline,
      );
    } finally {
      _finishedWatching();
    }
  }

  void _finishedWatching() {
    enteringTheater = false;
    if (!mounted) return;
    if (_pendingHandoff != null) {
      unawaited(_playPendingHandoff());
    } else if (tab == 0) {
      // Keep the current ranking and scroll position; update progress only.
      setState(() {});
    }
  }

  Future<void> _pushTheater(
    Drama drama,
    int index, {
    Episode? file,
    ImageProvider? poster,
    bool preferOffline = false,
    int? resumeMs,
    StartupRecommendations? recommendations,
  }) async {
    if (_pendingHandoff != null) return;
    final direct = _showStartup;
    final enteringFullscreen = kIsWeb ? null : _nativeFullscreen(true);
    try {
      if (kIsWeb && resumeMs == null) setTheaterFullscreen(true).ignore();
      if (!direct && enteringFullscreen != null) await enteringFullscreen;
      if (!mounted || _pendingHandoff != null) return;

      Widget buildTheater(BuildContext context) {
        final theme = Theme.of(context);
        return Theme(
          data: theme.brightness == Brightness.dark
              ? theme
              : theaterTheme(
                  Brightness.dark,
                  null,
                  Palette.monet,
                  seed: theme.colorScheme.primary,
                ),
          child: Theater(
            library: library,
            drama: drama,
            initial: index,
            initialFile: file,
            initialPositionMs: resumeMs,
            recommendations: recommendations,
            onReceiveHandoff: _prepareHandoff,
            preferOffline: preferOffline,
            poster: poster,
            allowSmallWindow: widget.preferences.allowSmallWindow,
            preferences: widget.preferences,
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
        title: Text(ctx.zh('清空观看历史？', '清空觀看歷史？')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.zh('取消', '取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.zh('清空', '清空')),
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

  Widget _catalog(BuildContext context, {required bool history}) {
    final seen = <String>{};
    final screenWidth = MediaQuery.sizeOf(context).width;
    final wide = screenWidth >= 760;
    final compact = screenWidth < 360;
    final filterSize = compact ? 12.0 : 13.0;
    final insets = wide ? 36.0 : 16.0;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final reduced = TheaterMotion.reduced(context);
    final keyboardOpen =
        !history && MediaQuery.viewInsetsOf(context).bottom > 0;
    final searchField = SearchBar(
      controller: search,
      leading: const Icon(Icons.search_rounded),
      hintText: context.zh('搜索剧名或题材', '搜尋劇名或題材'),
      onChanged: _searchChanged,
      onSubmitted: _submitSearch,
      textInputAction: TextInputAction.search,
      trailing: [
        if (query.isNotEmpty)
          IconButton(
            tooltip: context.zh('清除搜索', '清除搜尋'),
            icon: const Icon(Icons.close_rounded),
            onPressed: _clearSearch,
          ),
        IconButton(
          tooltip: context.zh('最近搜索', '最近搜尋'),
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
            loadingSeries: loadingSeries,
            onOpen: (drama, poster, episode) {
              if (!history && query.isNotEmpty) {
                unawaited(
                  _changeSearches(SearchHistoryAction.add, search.text),
                );
              }
              unawaited(_watch(drama, poster, episode));
            },
            emptyText: history
                ? context.zh('还没有观看记录', '還沒有觀看紀錄')
                : onlyFavorites
                ? context.zh('没有匹配的收藏', '沒有符合的收藏')
                : query.isNotEmpty
                ? context.zh('没有找到相关剧目', '沒有找到相關劇目')
                : context.zh('没有匹配的剧目', '沒有符合的劇目'),
          );
    final labels = [
      context.zh('猜你喜欢', '猜你喜歡'),
      context.zh('红果短剧', '紅果短劇'),
      context.zh('红果漫剧', '紅果漫劇'),
    ];
    final scroll = CustomScrollView(
      key: PageStorageKey(history ? 'history' : 'catalog'),
      controller: history ? null : _catalogScroll,
      physics: history ? null : const AlwaysScrollableScrollPhysics(),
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
                    if (!history &&
                        screenWidth >= (onlyFavorites ? 420 : 360) &&
                        MediaQuery.textScalerOf(context).scale(28) <= 34) ...[
                      DecoratedBox(
                        decoration: ShapeDecoration(
                          color: colors.primaryContainer,
                          shape: MaterialShapeBorder(
                            shape: MaterialShapes.cookie9Sided,
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(
                            Icons.movie_filter_rounded,
                            size: 24,
                            color: colors.onPrimaryContainer,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Flexible(
                      child: Text(
                        history
                            ? context.zh('历史纪录', '歷史紀錄')
                            : onlyFavorites
                            ? context.zh('我的收藏', '我的收藏')
                            : context.zh('剧场', '劇場'),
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
                        tooltip: context.zh('接力续看', '接力續看'),
                        icon: const Icon(Icons.qr_code_scanner_rounded),
                        onPressed: _receiveHandoff,
                      ),
                    if (!history)
                      IconButton(
                        tooltip: refreshing
                            ? context.zh('正在刷新榜单', '正在重新整理榜單')
                            : refreshFailed
                            ? context.zh('刷新推荐（使用缓存榜单）', '重新整理推薦（使用快取榜單）')
                            : context.zh('刷新推荐', '重新整理推薦'),
                        icon: AnimatedSwitcher(
                          duration: TheaterMotion.duration(
                            context,
                            Durations.short3,
                          ),
                          switchInCurve: Easing.emphasizedDecelerate,
                          switchOutCurve: Easing.emphasizedAccelerate,
                          child: refreshing && !reduced
                              ? const SizedBox.square(
                                  key: ValueKey('refreshing'),
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(
                                  Icons.refresh_rounded,
                                  key: ValueKey('refresh'),
                                ),
                        ),
                        onPressed: refreshing
                            ? null
                            : () => _refreshCharts(manual: true),
                      ),
                    if (!history)
                      IconButton(
                        tooltip: widget.preferences.columns == 2
                            ? context.zh('切换为单列', '切換為單列')
                            : context.zh('切换为双列', '切換為雙列'),
                        icon: Icon(
                          widget.preferences.columns == 2
                              ? Icons.view_agenda_outlined
                              : Icons.grid_view_rounded,
                        ),
                        onPressed: () => context.choosePreference(
                          widget.preferences,
                          'columns',
                          widget.preferences.columns == 2 ? '1' : '2',
                        ),
                      ),
                    if (!history)
                      IconButton.filledTonal(
                        tooltip: onlyFavorites
                            ? context.zh('退出收藏', '退出收藏')
                            : context.zh('我的收藏', '我的收藏'),
                        isSelected: onlyFavorites,
                        icon: const Icon(Icons.bookmarks_outlined),
                        selectedIcon: const Icon(Icons.bookmarks_rounded),
                        onPressed: () {
                          selectionFeedback();
                          setState(() => onlyFavorites = !onlyFavorites);
                        },
                      ),
                    if (history &&
                        (library.history.isNotEmpty || library.historyDamaged))
                      IconButton(
                        tooltip: context.zh('清空历史', '清空歷史'),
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
                    ? context.zh('记录无法读取，清空历史后可重新记录。', '紀錄無法讀取，清空歷史後可重新記錄。')
                    : context.zh('记录未能保存到设备。', '紀錄未能儲存到裝置。'),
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
                  if (!wide) ...[searchField, const SizedBox(height: 10)],
                  Wrap(
                    spacing: compact ? 4 : 5,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (widget.autoPlayRecommendations)
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: EdgeInsets.symmetric(
                              horizontal: compact ? 6 : 9,
                            ),
                            tapTargetSize: MaterialTapTargetSize.padded,
                            textStyle: theme.textTheme.labelLarge?.copyWith(
                              fontSize: filterSize,
                              fontWeight: FontWeight.w700,
                            ),
                            iconSize: 18,
                          ),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(context.zh('播放推荐', '播放推薦')),
                          onPressed: () => unawaited(_playRecommendations()),
                        ),
                      for (final item in _Filter.values)
                        ChoiceChip(
                          chipAnimationStyle: TheaterMotion.chip(context),
                          materialTapTargetSize: MaterialTapTargetSize.padded,
                          padding: EdgeInsets.symmetric(
                            horizontal: compact
                                ? 1
                                : screenWidth < 380
                                ? 4
                                : 7,
                            vertical: compact ? 8 : 7,
                          ),
                          labelPadding: const EdgeInsets.symmetric(
                            horizontal: 4,
                          ),
                          labelStyle: theme.textTheme.labelLarge?.copyWith(
                            fontSize: filterSize,
                            fontWeight: filter == item
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: filter == item
                                ? colors.onSecondaryContainer
                                : colors.onSurfaceVariant,
                          ),
                          side: BorderSide(
                            color: filter == item
                                ? colors.secondaryContainer
                                : colors.outlineVariant,
                          ),
                          label: Text(labels[item.index]),
                          showCheckmark: false,
                          selected: filter == item,
                          onSelected: (_) {
                            selectionFeedback();
                            _setFilter(item);
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 4,
                    child: searchLoading && reduced
                        ? Semantics(
                            liveRegion: true,
                            label: context.zh('正在搜索', '正在搜尋'),
                            child: ColoredBox(color: colors.secondaryContainer),
                          )
                        : searchLoading
                        ? LinearProgressIndicator(
                            minHeight: 3,
                            semanticsLabel: context.zh('正在搜索', '正在搜尋'),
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
                      context.zh('在线搜索暂不可用，显示本机结果', '線上搜尋暫不可用，顯示本機結果'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _retrySearch,
                    child: Text(context.zh('重试', '重試')),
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
                  for (final p in library.history)
                    if (seen.add(p.drama)) ?library.byId[p.drama],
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
                            child: Text(context.zh('重试推荐', '重試推薦')),
                          ),
                        ),
                      );
                    }
                    if (!snapshot.hasData) {
                      return const SliverToBoxAdapter(
                        child: Center(child: CircularProgressIndicator()),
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
    if (history) return scroll;
    return RefreshIndicator(
      notificationPredicate: (notification) =>
          !onlyFavorites &&
          query.isEmpty &&
          defaultScrollNotificationPredicate(notification),
      onRefresh: () => _refreshCharts(manual: true),
      child: scroll,
    );
  }

  @override
  Widget build(BuildContext context) => _showStartup
      ? const PlaybackStartup()
      : ListenableBuilder(
          listenable: widget.preferences,
          builder: (context, _) {
            final searchKeyboardOpen =
                tab == 0 && MediaQuery.viewInsetsOf(context).bottom > 0;
            final page = switch (tab) {
              0 => ListenableBuilder(
                listenable: Listenable.merge([
                  if (onlyFavorites) library.favorites,
                  library.catalogChanges,
                ]),
                builder: (context, _) => _catalog(context, history: false),
              ),
              1 => ListenableBuilder(
                listenable: library,
                builder: (context, _) => _catalog(context, history: true),
              ),
              2 => downloadsPage(
                library.downloadCatalog,
                (d, e) => _watch(library.byId[d.id] ?? d, null, e, true),
                bottomInset: TheaterNavigation.contentInset(context),
              ),
              _ => Settings(
                widget.preferences,
                bottomInset: TheaterNavigation.contentInset(context),
              ),
            };
            final colors = Theme.of(context).colorScheme;
            return Scaffold(
              body: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      widget.preferences.palette == Palette.amoled
                          ? colors.surface
                          : colors.surfaceContainerHigh,
                      colors.surface,
                    ],
                    stops: const [0, .65],
                  ),
                ),
                child: SafeArea(
                  child: Stack(
                    children: [
                      Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1060),
                          child: MotionIn(
                            key: ValueKey(tab),
                            from: const Offset(0, 16),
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
              ),
            );
          },
        );
}
