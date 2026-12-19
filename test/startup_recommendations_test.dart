import 'package:flutter_test/flutter_test.dart';
import 'package:sableen/src/rust/api/library.dart';
import 'package:sableen/startup_recommendations.dart';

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
    popular: popular,
    now: _now,
  );
}

void main() {
  test('A full comic premiere beats a popular live drama or a preview', () {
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
    expect(recommendations.first?.season, comic);
    expect(recommendations.after(comic)?.season, live);
    expect(recommendations.after(live)?.season, clip);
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
    expect(
      _rank(catalog, history: history, popular: [newCity.id]).first?.season,
      newCostume,
    );
    final recommendations = _rank(
      catalog,
      history: history,
      historyTitles: [favorite],
      favorites: {favorite.id},
      popular: [newCity.id],
    );
    expect(recommendations.first?.season, newCrime);
    expect(recommendations.after(newCostume)?.season, newCity);
    expect(recommendations.after(newCity)?.season, watched);
  });

  test('Recent sustained viewing outweighs older viewing', () {
    final old = _title('旧修仙', '修仙');
    final recent = _title('旧推理', '推理');
    final fantasy = _title('新修仙', '修仙');
    final mystery = _title('新推理', '推理');
    final recommendations = _rank(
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
    );
    expect(recommendations.first?.season, mystery);
  });

  test('A preferred genre outranks the default comic preference', () {
    final favorite = _title('收藏推理', '推理');
    final live = _title('暗巷来信', '推理');
    final comic = _title('飞升之路', '修仙');
    final recommendations = _rank(
      [comic, live],
      live: {live.id},
      historyTitles: [favorite],
      favorites: {favorite.id},
      popular: [comic.id],
    );
    expect(recommendations.first?.season, live);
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
    expect(recommendations.first?.season, edition);
    expect(recommendations.after(edition)?.season, next);
    expect(recommendations.after(next), isNull);
  });
}
