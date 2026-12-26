import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'design.dart';

enum PlaybackIssue {
  worker,
  unavailable,
  empty,
  limited,
  busy,
  denied,
  missingVideo;

  String message(BuildContext context) => switch (this) {
    worker => context.tr(
      '在线播放需要浏览器启用 Service Worker',
      '線上播放需要瀏覽器啟用 Service Worker',
      'Online playback requires service workers in your browser',
    ),
    unavailable => context.tr(
      '本集暂无可用片源',
      '本集暫無可用片源',
      'No playback source is available for this episode.',
    ),
    empty => context.tr(
      '红果未返回本集的播放地址',
      '紅果未回傳本集的播放網址',
      'Hongguo returned no video address for this episode.',
    ),
    limited => context.tr(
      '红果已限制请求频率，请稍后再试',
      '紅果已限制請求頻率，請稍後再試',
      'Hongguo is limiting requests. Try again later.',
    ),
    busy => context.tr(
      '红果暂时无法提供本集，请稍后再试',
      '紅果暫時無法提供本集，請稍後再試',
      'Hongguo cannot serve this episode right now. Try again later.',
    ),
    denied => context.tr(
      '片源暂不接受播放请求',
      '片源暫不接受播放請求',
      'The video provider declined the request.',
    ),
    missingVideo => context.tr(
      '无法解码本集画面',
      '無法解碼本集畫面',
      'Could not decode video for this episode.',
    ),
  };
}

class PlaybackFailure extends StatelessWidget {
  const PlaybackFailure({
    super.key,
    required this.issue,
    this.retry,
    this.retryLabel,
    this.episodePage,
    this.details,
  });

  final PlaybackIssue? issue;
  final VoidCallback? retry;
  final String? retryLabel;
  final Uri? episodePage;
  final Uri? details;

  Future<void> _openDetails(BuildContext context, Uri url) async {
    try {
      if (await launchUrl(
        url,
        mode: LaunchMode.externalApplication,
        webOnlyWindowName: const bool.fromEnvironment('SABLEEN_HARMONY')
            ? '_self'
            : null,
      )) {
        return;
      }
    } on Exception {
      // The system may have no handler for web links.
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          context.tr(
            '无法打开红果官网',
            '無法開啟紅果官網',
            'Could not open the Hongguo website.',
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = TextStyle(color: colors.onMedia);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            if (issue case final reason?)
              Text(
                reason.message(context),
                textAlign: TextAlign.center,
                style: text,
              ),
            FilledButton.tonalIcon(
              onPressed: retry,
              icon: const Icon(Icons.refresh_rounded),
              label: Text(
                retryLabel ??
                    context.tr('播放失败，重试', '播放失敗，重試', 'Playback failed. Retry.'),
              ),
            ),
            if (episodePage ?? details case final page?)
              TextButton.icon(
                onPressed: () => _openDetails(context, page),
                style: TextButton.styleFrom(foregroundColor: colors.onMedia),
                icon: const Icon(Icons.open_in_new_rounded),
                label: Text(
                  episodePage != null
                      ? context.tr(
                          '在红果官网查看本集',
                          '在紅果官網查看本集',
                          'View episode on Hongguo',
                        )
                      : context.tr(
                          '在红果官网查看本剧',
                          '在紅果官網查看本劇',
                          'View series on Hongguo',
                        ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class PlaybackBadge extends StatelessWidget {
  const PlaybackBadge({
    super.key,
    required this.leading,
    required this.label,
    this.tonal = false,
  });

  final Widget leading;
  final String label;
  final bool tonal;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final foreground = tonal
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onMedia;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: tonal
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.scrim.withValues(alpha: .87),
          shape: const StadiumBorder(),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 18, 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconTheme(
                data: IconThemeData(color: foreground, size: 20),
                child: leading,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: foreground,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keeps the current texture mounted and lets short gaps pass without a flash.
class PlaybackWait extends StatefulWidget {
  const PlaybackWait({
    super.key,
    required this.label,
    this.poster,
    this.showPosterImmediately = false,
  });

  final String? label;
  final ImageProvider? poster;
  final bool showPosterImmediately;

  @override
  State<PlaybackWait> createState() => _PlaybackWaitState();
}

class _PlaybackWaitState extends State<PlaybackWait> {
  Timer? _delay;
  bool _showStatus = false;
  ImageProvider? _cover;

  @override
  void initState() {
    super.initState();
    if (widget.label != null) _start();
  }

  void _start() {
    _cover = widget.showPosterImmediately ? widget.poster : null;
    _delay = Timer(Durations.short4, () {
      setState(() {
        _showStatus = true;
        _cover = widget.poster;
      });
    });
  }

  @override
  void didUpdateWidget(PlaybackWait oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.label == null) {
      _delay?.cancel();
      _showStatus = false;
      if (TheaterMotion.reduced(context)) _cover = null;
    } else if (oldWidget.label == null) {
      _start();
    } else if (_showStatus || widget.showPosterImmediately) {
      _cover = widget.poster;
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.label;
    final reduced = TheaterMotion.reduced(context);
    if (_cover == null && !_showStatus) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_cover case final image?)
            AnimatedOpacity(
              opacity: label == null ? 0 : 1,
              duration: TheaterMotion.duration(context, Durations.short3),
              curve: Easing.standardAccelerate,
              onEnd: () {
                if (widget.label == null) setState(() => _cover = null);
              },
              child: ColoredBox(
                color: colors.scrim,
                child: Image(
                  image: image,
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          if (_showStatus && label != null)
            Center(
              child: Semantics(
                label: label,
                liveRegion: true,
                excludeSemantics: true,
                child: PlaybackBadge(
                  label: label,
                  leading: reduced
                      ? const Icon(Icons.hourglass_top_rounded)
                      : SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            color: colors.onMedia,
                            strokeWidth: 2,
                          ),
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
