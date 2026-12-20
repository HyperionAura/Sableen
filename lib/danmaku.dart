import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'src/rust/api/theater.dart';

class DanmakuSettings {
  const DanmakuSettings({
    this.enabled = true,
    this.rows = 4,
    this.speed = 1,
    this.opacity = .85,
    this.cues = const [],
  });

  final bool enabled;
  final int rows;
  final double speed;
  final double opacity;
  final List<DanmakuCue> cues;

  DanmakuSettings withCues(List<DanmakuCue> value) => DanmakuSettings(
    enabled: enabled,
    rows: rows,
    speed: speed,
    opacity: opacity,
    cues: value,
  );
}

class DanmakuSettingsDialog extends StatefulWidget {
  const DanmakuSettingsDialog({super.key, required this.initial});
  final DanmakuSettings initial;

  @override
  State<DanmakuSettingsDialog> createState() => _DanmakuSettingsDialogState();
}

class _DanmakuSettingsDialogState extends State<DanmakuSettingsDialog> {
  final source = TextEditingController();
  late bool enabled = widget.initial.enabled;
  late int rows = widget.initial.rows;
  late double speed = widget.initial.speed;
  late double opacity = widget.initial.opacity;
  late List<DanmakuCue> cues = widget.initial.cues;
  bool parsing = false;
  bool invalid = false;

  @override
  void dispose() {
    source.dispose();
    super.dispose();
  }

  Future<void> _apply() async {
    final text = source.text.trim();
    if (text.isNotEmpty) {
      setState(() {
        parsing = true;
        invalid = false;
      });
      try {
        cues = await parseDanmaku(json: text);
      } catch (_) {
        if (mounted) {
          setState(() {
            parsing = false;
            invalid = true;
          });
        }
        return;
      }
    }
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    Navigator.pop(
      context,
      DanmakuSettings(
        enabled: enabled,
        rows: rows,
        speed: speed,
        opacity: opacity,
        cues: cues,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(context.tr('弹幕设置', '彈幕設定', 'On-screen comments')),
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(context.tr('显示弹幕', '顯示彈幕', 'Show on-screen comments')),
            value: enabled,
            onChanged: (value) => setState(() => enabled = value),
          ),
          Text('${context.tr('显示行数', '顯示行數', 'Number of rows')} $rows'),
          Slider(
            value: rows.toDouble(),
            min: 1,
            max: 8,
            divisions: 7,
            onChanged: (value) => setState(() => rows = value.round()),
          ),
          Text(
            '${context.tr('滚动速度', '捲動速度', 'Scroll speed')} ${speed.toStringAsFixed(1)}×',
          ),
          Slider(
            value: speed,
            min: .5,
            max: 2,
            divisions: 15,
            onChanged: (value) => setState(() => speed = value),
          ),
          Text(
            '${context.tr('不透明度', '不透明度', 'Opacity')} ${(opacity * 100).round()}%',
          ),
          Slider(
            value: opacity,
            min: .2,
            max: 1,
            divisions: 16,
            onChanged: (value) => setState(() => opacity = value),
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${context.tr('已载入', '已載入', 'Loaded')} ${cues.length}',
                ),
              ),
              if (cues.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() => cues = const []),
                  child: Text(context.tr('移除弹幕', '移除彈幕', 'Remove comments')),
                ),
            ],
          ),
          TextField(
            controller: source,
            enabled: !parsing,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: context.tr(
                '导入当前集的弹幕 JSON',
                '匯入目前集的彈幕 JSON',
                'Import comments for this episode (JSON)',
              ),
              hintText: context.tr(
                '[{"time_ms": 1500, "text": "内容"}]',
                '[{"time_ms": 1500, "text": "內容"}]',
                '[{"time_ms": 1500, "text": "Comment"}]',
              ),
              errorText: invalid
                  ? context.tr(
                      '弹幕格式不正确',
                      '彈幕格式不正確',
                      'Invalid comment file format',
                    )
                  : null,
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(context.tr('取消', '取消', 'Cancel')),
      ),
      FilledButton(
        onPressed: parsing ? null : _apply,
        child: Text(context.tr('应用', '套用', 'Apply')),
      ),
    ],
  );
}

class DanmakuOverlay extends StatefulWidget {
  const DanmakuOverlay({
    super.key,
    required this.position,
    required this.settings,
    required this.rate,
  });
  final ValueListenable<int> position;
  final DanmakuSettings settings;

  /// Media time per wall-clock second. Zero freezes the overlay.
  final double rate;

  @override
  State<DanmakuOverlay> createState() => _DanmakuOverlayState();
}

int _firstCueAfter(List<DanmakuCue> cues, double time) {
  var start = 0;
  var end = cues.length;
  while (start < end) {
    final middle = (start + end) ~/ 2;
    if (cues[middle].timeMs <= time) {
      start = middle + 1;
    } else {
      end = middle;
    }
  }
  return start;
}

class _DanmakuOverlayState extends State<DanmakuOverlay>
    with SingleTickerProviderStateMixin {
  final _layoutCache = _DanmakuLayoutCache();
  late final _clock = AnimationController.unbounded(vsync: this);
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    widget.position.addListener(_sync);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = TheaterMotion.reduced(context);
    _sync();
  }

  @override
  void didUpdateWidget(DanmakuOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.position != widget.position) {
      oldWidget.position.removeListener(_sync);
      widget.position.addListener(_sync);
    }
    if (oldWidget.position != widget.position ||
        oldWidget.settings != widget.settings ||
        oldWidget.rate != widget.rate) {
      _sync();
    }
  }

  // Bridge sparse decoder timestamps on the display clock. Stop interpolating
  // if samples cease, and skip frame scheduling between groups of comments.
  void _sync() {
    final now = widget.position.value.toDouble();
    final settings = widget.settings;
    final cues = settings.cues;
    final first = _firstCueAfter(cues, now - 8000 / settings.speed);
    const horizon = Duration(milliseconds: 400);
    final target = now + horizon.inMilliseconds * widget.rate;
    if (_reduced ||
        widget.rate <= 0 ||
        first == cues.length ||
        cues[first].timeMs > target) {
      _clock.value = now;
      return;
    }
    if (!_clock.isAnimating || (_clock.value - now).abs() > 100) {
      _clock.value = now;
    }
    _clock.animateTo(target, duration: horizon);
  }

  @override
  void dispose() {
    widget.position.removeListener(_sync);
    _clock.dispose();
    _layoutCache.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final style = (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
      color: colors.onMedia.withValues(alpha: widget.settings.opacity),
      fontSize: 17,
      fontWeight: FontWeight.w600,
      shadows: [
        Shadow(color: colors.scrim.withValues(alpha: .87), blurRadius: 3),
      ],
    );
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _DanmakuPainter(
            _clock,
            widget.settings,
            _layoutCache,
            _reduced,
            style,
          ),
        ),
      ),
    );
  }
}

class _DanmakuLayoutCache {
  static const _limit = 64;
  final _text = <String, TextPainter>{};
  double? _width;
  late TextStyle _style;

  void prepare(double width, TextStyle style) {
    if (width == _width && style == _style) return;
    clear();
    _width = width;
    _style = style;
  }

  TextPainter get(String text) {
    final retained = _text.remove(text);
    if (retained != null) return _text[text] = retained;
    if (_text.length == _limit) _text.remove(_text.keys.first)?.dispose();
    return _text[text] = TextPainter(
      text: TextSpan(text: text, style: _style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: _width!);
  }

  void clear() {
    for (final layout in _text.values) {
      layout.dispose();
    }
    _text.clear();
  }
}

class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter(
    this.position,
    this.settings,
    this.cache,
    this.reduced,
    this.style,
  ) : super(repaint: position);
  final Animation<double> position;
  final DanmakuSettings settings;
  final _DanmakuLayoutCache cache;
  final bool reduced;
  final TextStyle style;

  @override
  void paint(Canvas canvas, Size size) {
    final rows = math.min(
      settings.rows,
      math.max(0, (size.height * .45 - 44) ~/ 25),
    );
    if (rows == 0 || size.width <= 0) return;
    final timespan = 8000 / settings.speed;
    final before = position.value - timespan;
    final cues = settings.cues;
    final start = _firstCueAfter(cues, before);
    if (start == cues.length || cues[start].timeMs > position.value) return;
    final laneEdge = List<double>.filled(rows, double.negativeInfinity);
    cache.prepare(size.width * .85, style);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var i = start; i < math.min(cues.length, start + rows * 8); i++) {
      final cue = cues[i];
      if (cue.timeMs > position.value) break;
      final painter = cache.get(cue.text);
      final x = reduced
          ? 12.0
          : size.width -
                (position.value - cue.timeMs) /
                    timespan *
                    (size.width + painter.width);
      final lane = i % rows;
      if (x > laneEdge[lane] + 12) {
        painter.paint(canvas, Offset(x, 44 + 25.0 * lane));
        laneEdge[lane] = x + painter.width;
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DanmakuPainter oldDelegate) =>
      oldDelegate.settings != settings ||
      oldDelegate.position != position ||
      oldDelegate.style != style ||
      oldDelegate.reduced != reduced;
}
