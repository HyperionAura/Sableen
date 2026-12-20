import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'episode_media.dart';
import 'download_web_queue.dart' if (dart.library.io) 'download_queue.dart';
import 'download_status.dart';
import 'expressive_activity.dart';
import 'player_sheet.dart';
import 'src/rust/api/library.dart';
export 'download_web_queue.dart'
    if (dart.library.io) 'download_queue.dart'
    show prepareCencPlayback;

final _downloads = DownloadQueue();

Future<(Drama, Episode)?> showDownloadLibrary(
  BuildContext context,
  List<Drama> catalog,
) => showPlayerSheet<(Drama, Episode)>(
  context: context,
  rotated: false,
  sidePanel: true,
  builder: (context) => _DownloadSheet(
    catalog,
    null,
    null,
    play: (drama, episode) => Navigator.pop(context, (drama, episode)),
  ),
);

Future<String?> offlinePath(Episode episode) async {
  try {
    return await _downloads.playbackPath(episode);
  } catch (_) {
    return null;
  }
}

void releaseOfflinePath(String? path) => _downloads.releasePath(path);

Future<String> playbackUrl(Episode episode) async => mediaUrl(episode);

bool hasPlaybackDownload(Episode episode) =>
    episode.sha256 != null &&
    _downloads.jobs[episode.sha256]?.state == DownloadState.saved;

Future<void> showPlaybackDownloads(
  BuildContext context,
  List<Drama> catalog, {
  Drama? drama,
  Episode? episode,
  bool rotated = false,
}) => showPlayerSheet<void>(
  context: context,
  rotated: rotated,
  builder: (_) => _DownloadSheet(catalog, drama, episode),
);

Widget downloadButton(
  List<Drama> catalog, {
  Drama? drama,
  Episode? episode,
  bool rotated = false,
  bool dense = false,
}) => Builder(
  builder: (context) {
    void open() => showPlaybackDownloads(
      context,
      catalog,
      drama: drama,
      episode: episode,
      rotated: rotated,
    );
    if (dense) {
      return playerActionButton(
        context,
        tooltip: context.zh('离线下载', '離線下載'),
        icon: const Icon(Icons.download_outlined),
        onPressed: open,
      );
    }
    return IconButton.filledTonal(
      tooltip: context.zh('离线下载', '離線下載'),
      icon: const Icon(Icons.download_outlined),
      onPressed: open,
    );
  },
);

class _DownloadSheet extends StatefulWidget {
  const _DownloadSheet(this.catalog, this.drama, this.episode, {this.play});
  final void Function(Drama, Episode)? play;
  final List<Drama> catalog;
  final Drama? drama;
  final Episode? episode;
  @override
  State<_DownloadSheet> createState() => _DownloadSheetState();
}

class _DownloadSheetState extends State<_DownloadSheet> {
  late final restored = _downloads.restore(widget.catalog);
  late final _titlesByHash = <String, Drama>{
    for (final drama in widget.catalog.reversed)
      for (final episode in drama.episodes)
        for (final file in episode.files) ?file.sha256: drama,
  };
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _downloads,
    builder: (context, _) {
      final episode = widget.episode;
      final drama = widget.drama;
      final current = _downloads.jobs[episode?.sha256];
      final jobs = _downloads.jobs.values.toList();
      if (current != null && jobs.last != current) {
        jobs.remove(current);
        jobs.add(current);
      }
      final canResume =
          _downloads.paused || jobs.any((j) => j.state == DownloadState.paused);
      final hasPending = jobs.any(
        (job) =>
            job.state != DownloadState.saved &&
            job.state != DownloadState.failed,
      );
      return Column(
        children: [
          ListTile(
            title: Semantics(
              header: true,
              child: Text(context.zh('离线下载', '離線下載')),
            ),
            trailing: IconButton(
              tooltip: context.zh('关闭下载', '關閉下載'),
              icon: const Icon(Icons.close_rounded),
              onPressed: () => Navigator.pop(context),
            ),
          ),
          if (hasPending)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: () => _downloads.setPaused(!canResume),
                child: Text(
                  canResume
                      ? context.zh('全部继续', '全部繼續')
                      : context.zh('全部暂停', '全部暫停'),
                ),
              ),
            ),
          if (drama != null && episode?.sha256 != null)
            Wrap(
              spacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => _downloads.add(drama.title, episode),
                  icon: const Icon(Icons.download),
                  label: Text('${context.zh('下载', '下載')} ${episode!.title}'),
                ),
                if (drama.fullEpisodes.length > 1)
                  TextButton(
                    onPressed: () {
                      for (final e in drama.fullEpisodes) {
                        _downloads.add(drama.title, e);
                      }
                    },
                    child: Text(
                      context.zh(
                        '下载已收录的 ${drama.fullEpisodes.length} 集正片',
                        '下載已收錄的 ${drama.fullEpisodes.length} 集正片',
                      ),
                    ),
                  ),
              ],
            ),
          Expanded(
            child: FutureBuilder<void>(
              future: restored,
              builder: (context, snapshot) {
                if (snapshot.hasError && jobs.isEmpty) {
                  return Center(
                    child: Text(context.zh('无法读取下载目录', '無法讀取下載目錄')),
                  );
                }
                if (snapshot.connectionState != ConnectionState.done &&
                    jobs.isEmpty) {
                  return Center(
                    child: ExpressiveActivity(
                      label: context.zh('正在加载下载', '正在載入下載'),
                    ),
                  );
                }
                if (jobs.isEmpty) {
                  return Center(child: Text(context.zh('暂无下载', '暫無下載')));
                }
                return ListView.builder(
                  itemCount: jobs.length,
                  itemBuilder: (context, i) {
                    final job = jobs[jobs.length - 1 - i];
                    final saved = widget.play == null
                        ? null
                        : _titlesByHash[job.episode.sha256];
                    final label = switch (job.state) {
                      DownloadState.queued => context.zh('排队中', '排隊中'),
                      DownloadState.fetching =>
                        '${context.zh('下载中', '下載中')} ${(100 * job.received ~/ job.episode.bytes!).clamp(0, 99)}%',
                      DownloadState.verifying => context.zh('正在校验', '正在校驗'),
                      DownloadState.saved => context.zh('已保存', '已儲存'),
                      DownloadState.paused => context.zh('已暂停', '已暫停'),
                      DownloadState.failed =>
                        '${context.zh('下载失败', '下載失敗')} · ${job.error}',
                    };
                    return ListTile(
                      onTap: job.state == DownloadState.saved && saved != null
                          ? () => widget.play!(saved, job.episode)
                          : null,
                      title: Text(
                        [
                          job.title,
                          job.episode.title,
                          if (job.episode.encodings
                                  ?.where((f) => f.sha256 == job.episode.sha256)
                                  .firstOrNull
                              case final file?)
                            '${file.width}×${file.height}',
                        ].join(' · '),
                      ),
                      subtitle: Text(label),
                      trailing: job.state == DownloadState.failed
                          ? IconButton(
                              tooltip: context.zh('重试', '重試'),
                              icon: const Icon(Icons.refresh),
                              onPressed: () =>
                                  _downloads.add(job.title, job.episode),
                            )
                          : [
                                  DownloadState.saved,
                                  DownloadState.paused,
                                ].contains(job.state) &&
                                !job.busy
                          ? IconButton(
                              tooltip: context.zh('移除下载', '移除下載'),
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () async {
                                try {
                                  await _downloads.remove(job);
                                } catch (_) {
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          context.zh(
                                            '文件正在使用或无法移除',
                                            '檔案正在使用或無法移除',
                                          ),
                                        ),
                                      ),
                                    );
                                  }
                                }
                              },
                            )
                          : null,
                    );
                  },
                );
              },
            ),
          ),
        ],
      );
    },
  );
}
