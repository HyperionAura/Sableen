import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/recommendation_rank.dart';
import 'package:sableen/src/rust/api/library.dart';
import 'package:sableen/startup_recommendations.dart';
import 'package:sableen/viewing_interests.dart';

const _full = Episode(
  id: '67890',
  title: '第1集',
  url: 'https://media.example/full',
  durationMs: 90000,
  listedMs: 90000,
);
const _preview = Episode(
  id: '67890',
  title: '第1集',
  url: 'https://media.example/preview',
  page: 'https://media.example/title',
  sha256: 'fixture',
  bytes: 1000,
  durationMs: 10000,
  listedMs: 90000,
);
const _now = 1700000000;

Drama _title(String name, String tag, {Episode episode = _full}) =>
    Drama(id: name, title: name, tags: [tag], episodes: [episode]);

Progress _watched(Drama title, int ms, {int updated = _now}) => Progress(
  drama: title.id,
  episode: _full.id,
  positionMs: ms,
  durationMs: _full.durationMs!,
  watchedMs: ms,
  updated: updated,
  completed: ms == _full.durationMs,
);

StartupRecommendations _rank(
  List<Drama> catalog, {
  Set<String> live = const {},
  List<Drama> historyTitles = const [],
  List<Progress> history = const [],
  Set<String> favorites = const {},
  List<String> popular = const [],
  Map<String, List<Drama>> editions = const {},
  int seed = 0,
  String? previousSeries,
}) {
  final titles = {
    for (final title in [...catalog, ...historyTitles]) title.id: title,
  };
  return StartupRecommendations(
    catalog: catalog,
    editions: (title) => editions[title.id] ?? [title],
    isComic: (title) => !live.contains(title.id),
    titleById: (id) => titles[id],
    history: history,
    favorites: favorites,
    popularRank: {for (final (rank, id) in popular.indexed) id: rank},
    now: _now,
    random: Random(seed),
    previousSeries: previousSeries,
  );
}

void main() {
  group('For You', () {
    List<Drama> mixed(
      List<Drama> titles, {
      int seed = 17,
      Set<String> lowerTier = const {},
      String? previous,
    }) {
      final interests = ViewingInterests(
        candidates: titles,
        titleById: (_) => null,
        history: const [],
        favorites: const [],
        now: _now,
      );
      return rankRecommendations<Drama>(
        [
          for (final title in titles)
            (
              title: title,
              item: title,
              tier: lowerTier.contains(title.id) ? 0 : 1,
              prior: title.title.startsWith('漫') ? 0.0 : 8.0,
            ),
        ],
        interests,
        Random(seed),
        previousSeries: previous,
        mixComics: (d) => d.title.startsWith('漫'),
      ).map((item) => item.title).toList();
    }

    test('every group keeps four comics despite stronger drama priors', () {
      final titles = [
        for (var i = 0; i < 76; i++) _title('短剧$i', '热门'),
        for (var i = 0; i < 64; i++) _title('漫剧$i', '题材${i % 6}'),
        _title('漫剧1第二季', '冒险'),
      ];
      for (var seed = 0; seed < 12; seed++) {
        final result = mixed(titles, seed: seed);
        expect(result, hasLength(80));
        expect(result.map(ViewingInterests.seriesKey).toSet(), hasLength(80));
        for (var i = 0; i < result.length; i += 5) {
          expect(
            result.skip(i).take(5).where((d) => d.title.startsWith('漫')),
            hasLength(4),
          );
        }
        expect(mixed(titles, seed: seed), result);
        final previous = ViewingInterests.seriesKey(result.first);
        expect(
          ViewingInterests.seriesKey(
            mixed(titles, seed: seed, previous: previous).first,
          ),
          isNot(previous),
        );
      }
    });

    test('scarcity never invents a slot or pulls a lower tier above a playable title', () {
      final comics = [for (var i = 0; i < 3; i++) _title('漫剧$i', '音乐')];
      final drama = _title('短剧', '悬疑');
      expect(mixed([]), isEmpty);
      expect(mixed(comics), unorderedEquals(comics));
      expect(mixed([...comics, drama]), unorderedEquals([...comics, drama]));
      final late = _title('漫剧新番', '悬疑');
      final result = mixed([...comics, drama, late], lowerTier: {late.id});
      expect(result.last, late);
      expect(result.take(4), unorderedEquals([...comics, drama]));
    });
  });

  test('Full premieres precede previews even when a preview is popular', () {
    final live = _title('真人剧', '都市');
    final comic = _title('漫剧正片', '古装');
    final clip = _title('漫剧预览', '古装', episode: _preview);
    const missing = Drama(
      id: 'missing',
      title: '缺少首集',
      tags: ['古装'],
      publishedIds: ['11111', '67890'],
      episodes: [_full],
    );
    final recommendations = _rank(
      [missing, clip, live, comic],
      live: {live.id},
      popular: [live.id, clip.id],
    );
    final first = recommendations.first!.season;
    final second = recommendations.after(first)!.season;
    expect([first, second], unorderedEquals([comic, live]));
    expect(recommendations.after(second)?.season, clip);
    expect(recommendations.after(clip), isNull);
  });

  test('Actual viewing and favorites outweigh popularity and a quick exit', () {
    final watched = _title('旧古装', '古装');
    final skipped = _title('旧都市', '都市');
    final favorite = _title('收藏悬疑', '悬疑');
    final newCrime = _title('新悬疑', '悬疑');
    final newCostume = _title('新古装', '古装');
    final newCity = _title('热门都市', '都市');
    final catalog = [newCity, newCrime, skipped, newCostume, watched];
    final history = [_watched(skipped, 2000), _watched(watched, 81000)];
    final leads = [
      for (var seed = 0; seed < 512; seed++)
        _rank(
          catalog,
          history: history,
          popular: [newCity.id],
          seed: seed,
        ).first!.season,
    ];
    expect(leads.where((d) => d == newCostume).length, greaterThan(256));
    expect(leads.where((d) => d == newCity).length, greaterThan(0));
    expect(
      leads.where((d) => d == skipped).length,
      lessThan(leads.where((d) => d == newCity).length),
    );
    final withFavorite = [
      for (var seed = 0; seed < 512; seed++)
        _rank(
          catalog,
          history: history,
          historyTitles: [favorite],
          favorites: {favorite.id},
          popular: [newCity.id],
          seed: seed,
        ).first!.season,
    ];
    expect(
      withFavorite.where((d) => d == newCrime).length,
      greaterThan(withFavorite.where((d) => d == newCostume).length),
    );
  });

  test('Recent sustained viewing outweighs older viewing', () {
    final old = _title('旧修仙', '修仙');
    final recent = _title('旧推理', '推理');
    final fantasy = _title('新修仙', '修仙');
    final mystery = _title('新推理', '推理');
    final leads = [
      for (var seed = 0; seed < 256; seed++)
        _rank(
          [fantasy, mystery],
          historyTitles: [old, recent],
          history: [
            _watched(
              old,
              90000,
              updated: _now - const Duration(days: 56).inSeconds,
            ),
            _watched(recent, 60000),
          ],
          seed: seed,
        ).first!.season,
    ];
    expect(leads.where((d) => d == mystery).length, greaterThan(192));
  });

  test('A preferred genre outranks the default comic preference', () {
    final favorite = _title('收藏推理', '推理');
    final live = _title('暗巷来信', '推理');
    final comic = _title('飞升之路', '修仙');
    final leads = [
      for (var seed = 0; seed < 256; seed++)
        _rank(
          [comic, live],
          live: {live.id},
          historyTitles: [favorite],
          favorites: {favorite.id},
          popular: [comic.id],
          seed: seed,
        ).first!.season,
    ];
    expect(leads.where((d) => d == live).length, greaterThan(192));
  });

  test('Verified editions are selected and successive swipes never loop', () {
    final first = _title('系列', '古装', episode: _preview);
    final sequel = _title('系列 第二季', '古装');
    const edition = Drama(
      id: 'full-edition',
      title: '系列',
      tags: ['古装'],
      episodes: [_full],
    );
    final next = _title('另一部', '悬疑');
    final recommendations = _rank(
      [first, sequel, next],
      editions: {
        first.id: [first, edition],
      },
    );
    final lead = recommendations.first!.season;
    final second = recommendations.after(lead)!.season;
    expect([lead, second], unorderedEquals([edition, next]));
    expect(recommendations.after(second), isNull);
    expect(recommendations.before(second)?.season, lead);
    expect(recommendations.before(lead), isNull);
  });

  test('The previous lead moves behind another premiere of the same tier', () {
    final titles = [_title('甲', '古装'), _title('乙', '悬疑')];
    final prior = _rank(titles, seed: 3).first!.season;
    final result = _rank(
      titles,
      seed: 3,
      previousSeries: ViewingInterests.seriesKey(prior),
    );
    expect(result.first?.season, isNot(prior));
    expect(result.after(result.first!.season)?.season, prior);
  });

  test('Diversity breaks up adjacent entries with the same genres', () {
    final titles = [
      _title('旧城案卷', '悬疑'),
      _title('长夜寻踪', '悬疑'),
      _title('庭前花开', '家庭'),
    ];
    final interests = ViewingInterests(
      candidates: titles,
      titleById: (_) => null,
      history: [],
      favorites: [],
      now: _now,
    );
    final ranked = rankRecommendations<Drama>(
      [
        for (final (i, title) in titles.indexed)
          (title: title, item: title, tier: 1, prior: i == 0 ? 1.0 : .2),
      ],
      interests,
      Random(9),
    );
    expect(ranked.map((row) => row.title), [titles[0], titles[2], titles[1]]);
  });

  test('Daily ranking preserves source tiers and diversifies after row 16', () {
    final verified = [for (var i = 0; i < 33; i++) _title('剧目$i', '都市')];
    final crime = _title('旧城案卷', '悬疑');
    final similar = _title('长夜寻踪', '悬疑');
    final family = _title('庭前花开', '家庭');
    final interests = ViewingInterests(
      candidates: [...verified, crime, similar, family],
      titleById: (_) => null,
      history: [],
      favorites: [],
      now: _now,
    );
    final ranked = rankRecommendations<Drama>(
      [
        for (final title in verified)
          (title: title, item: title, tier: 2, prior: 0),
        (title: crime, item: crime, tier: 1, prior: 2),
        (title: similar, item: similar, tier: 1, prior: 1),
        (title: family, item: family, tier: 1, prior: .3),
      ],
      interests,
      Random(9),
    );
    expect(ranked.take(33).map((row) => row.title), unorderedEquals(verified));
    expect(ranked.skip(33).map((row) => row.title), [crime, family, similar]);
  });

  test('Repeated skips teach genre avoidance and expire', () {
    final one = _title('寻踪', '悬疑');
    final two = _title('暗室', '悬疑');
    final similar = _title('无声', '悬疑');
    final other = _title('花园晚餐', '家庭');
    final catalog = {
      for (final d in [one, two, similar, other]) d.id: d,
    };
    ViewingInterests profile(Map<String, int> skips, int now) =>
        ViewingInterests(
          candidates: catalog.values,
          titleById: (id) => catalog[id],
          history: [],
          favorites: [],
          now: now,
          skips: skips,
        );
    expect(profile({one.id: _now}, _now).skipPenalty(similar), 0);
    final events = {one.id: _now, two.id: _now};
    final ranked = profile(events, _now);
    expect(ranked.skipPenalty(one), greaterThan(ranked.skipPenalty(similar)));
    expect(ranked.skipPenalty(similar), greaterThan(0));
    expect(ranked.skipPenalty(other), 0);
    expect(
      profile(
        events,
        _now + const Duration(days: 14).inSeconds,
      ).skipPenalty(similar),
      0,
    );
  });
}
