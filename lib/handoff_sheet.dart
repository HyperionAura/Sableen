import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'design.dart';
import 'episode_media.dart';
import 'playback_handoff.dart';
import 'player_sheet.dart';

const _nfc = OptionalMethodChannel('sableen/handoff_nfc');

Future<T?> _nfcCall<T>(String method, [Object? argument]) async {
  try {
    return await _nfc.invokeMethod<T>(method, argument);
  } on PlatformException {
    return null;
  }
}

bool get _canScan =>
    kIsWeb ||
    const {
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    }.contains(defaultTargetPlatform);

Future<PlaybackHandoff?> showHandoffShare(
  BuildContext context, {
  required PlaybackHandoff handoff,
  required String title,
  required String episode,
  required bool rotated,
  required bool canReceive,
}) {
  var receiving = false;
  return showPlayerSheet<PlaybackHandoff>(
    context: context,
    rotated: rotated,
    sidePanel: true,
    keyboardAware: canReceive,
    builder: (_) => StatefulBuilder(
      builder: (_, setPanelState) {
        void toggle() => setPanelState(() => receiving = !receiving);
        return receiving
            ? _HandoffReceiver(onShare: toggle)
            : _HandoffShare(
                handoff: handoff,
                title: title,
                episode: episode,
                onReceive: canReceive ? toggle : null,
              );
      },
    ),
  );
}

Future<PlaybackHandoff?> showHandoffReceiver(
  BuildContext context, {
  bool rotated = false,
}) => showPlayerSheet<PlaybackHandoff>(
  context: context,
  rotated: rotated,
  sidePanel: true,
  keyboardAware: true,
  builder: (_) => const _HandoffReceiver(),
);

class _HandoffShare extends StatefulWidget {
  const _HandoffShare({
    required this.handoff,
    required this.title,
    required this.episode,
    this.onReceive,
  });

  final PlaybackHandoff handoff;
  final String title, episode;
  final VoidCallback? onReceive;

  @override
  State<_HandoffShare> createState() => _HandoffShareState();
}

class _HandoffShareState extends State<_HandoffShare>
    with WidgetsBindingObserver {
  bool _canSend = false,
      _sending = false,
      _starting = false,
      _nfcFailed = false,
      _copied = false;
  int _shareRevision = 0;

  String get _link =>
      (kIsWeb ? widget.handoff.webLink(Uri.base) : widget.handoff.uri)
          .toString();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshNfc());
  }

  Future<void> _refreshNfc() async {
    final caps = await _nfcCall<Map<Object?, Object?>>('capabilities');
    if (mounted) setState(() => _canSend = caps?['send'] == true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshNfc());
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      if (_sending || _starting) _stop();
    }
  }

  void _stop() {
    _shareRevision++;
    unawaited(_nfcCall<void>('stopSending'));
    setState(() => _sending = _starting = false);
  }

  Future<void> _send() async {
    final revision = ++_shareRevision;
    setState(() {
      _starting = true;
      _nfcFailed = false;
    });
    final started =
        await _nfcCall<bool>('startSending', widget.handoff.uri.toString()) ==
        true;
    if (!mounted || revision != _shareRevision) return;
    setState(() {
      _starting = false;
      _sending = started;
      _nfcFailed = !started;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_sending || _starting) unawaited(_nfcCall<void>('stopSending'));
    super.dispose();
  }

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: _link));
      if (mounted) setState(() => _copied = true);
    } on PlatformException {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            context.tr('无法访问剪贴板', '無法存取剪貼簿', 'Could not access the clipboard'),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        _HandoffHeading(
          title: context.tr('分享续看进度', '分享續看進度', 'Share playback progress'),
          action: context.tr('接收', '接收', 'Receive'),
          onAction: widget.onReceive,
        ),
        const SizedBox(height: 12),
        _HandoffCard(
          child: Column(
            children: [
              Text(
                widget.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.episode} · ${playbackClock(widget.handoff.positionMs)}',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: const BorderRadius.all(TheaterCorners.large),
                child: QrImageView(
                  data: _link,
                  size: (constraints.maxWidth - 80).clamp(1.0, 220.0),
                  padding: const EdgeInsets.all(20),
                  backgroundColor: Colors.white,
                  semanticsLabel: context.tr(
                    '续看二维码',
                    '續看 QR Code',
                    'Playback QR code',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                context.tr(
                  '用另一台设备的 Sableen 扫码',
                  '用另一台裝置的 Sableen 掃碼',
                  'Scan with Sableen on another device',
                ),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              icon: Icon(_copied ? Icons.check_rounded : Icons.link_rounded),
              label: Text(
                _copied
                    ? context.tr('已复制', '已複製', 'Copied')
                    : context.tr('复制链接', '複製連結', 'Copy link'),
              ),
              onPressed: _copy,
            ),
            if (_canSend)
              FilledButton.tonalIcon(
                icon: const Icon(Icons.nfc_rounded),
                label: Text(
                  _sending
                      ? context.tr('停止碰一碰', '停止碰一碰', 'Stop sharing via NFC')
                      : context.tr('NFC 碰一碰', 'NFC 碰一碰', 'Share via NFC'),
                ),
                onPressed: _starting
                    ? null
                    : _sending
                    ? _stop
                    : _send,
              ),
          ],
        ),
        if (_sending)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              context.tr(
                '在接收设备选择 NFC 接收，再将两台设备的背面靠近。',
                '在接收裝置選擇 NFC 接收，再將兩台裝置的背面靠近。',
                'Select Receive via NFC on the other device, then bring the backs of the devices together.',
              ),
            ),
          ),
        if (_nfcFailed)
          Text(
            context.tr(
              '无法启动 NFC，可用二维码续看。',
              '無法啟動 NFC，可用 QR Code 續看。',
              'Could not start NFC. Scan the QR code to continue.',
            ),
          ),
      ],
    ),
  );
}

class _HandoffHeading extends StatelessWidget {
  const _HandoffHeading({
    required this.title,
    required this.action,
    this.onAction,
  });

  final String title, action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleLarge),
        ),
      ),
      if (onAction != null) ...[
        const SizedBox(width: 8),
        TextButton(onPressed: onAction, child: Text(action)),
      ],
    ],
  );
}

class _HandoffCard extends StatelessWidget {
  const _HandoffCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: TheaterCorners.panel,
    ),
    child: Padding(padding: const EdgeInsets.all(16), child: child),
  );
}

enum _ReceiveMode { choose, camera, link, nfc }

class _HandoffReceiver extends StatefulWidget {
  const _HandoffReceiver({this.onShare});

  final VoidCallback? onShare;

  @override
  State<_HandoffReceiver> createState() => _HandoffReceiverState();
}

class _HandoffReceiverState extends State<_HandoffReceiver> {
  bool _canReceive = false, _accepted = false;
  late _ReceiveMode _mode = _canScan ? _ReceiveMode.choose : _ReceiveMode.link;
  final _linkInput = TextEditingController();
  String? _error;
  int _receiveRevision = 0;

  void _selectMode(_ReceiveMode mode) {
    if (_mode == _ReceiveMode.nfc) {
      _receiveRevision++;
      unawaited(_nfcCall<void>('stopReceiving'));
    }
    setState(() {
      _mode = mode;
      _error = null;
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(_getCapabilities());
  }

  Future<void> _getCapabilities() async {
    final caps = await _nfcCall<Map<Object?, Object?>>('capabilities');
    if (mounted) setState(() => _canReceive = caps?['receive'] == true);
  }

  bool _accept(String? value) {
    if (_accepted || !mounted || ModalRoute.isCurrentOf(context) == false) {
      return false;
    }
    final payload = value == null ? null : PlaybackHandoff.parse(value.trim());
    if (payload == null) return false;
    _accepted = true;
    Navigator.pop(context, payload);
    return true;
  }

  void _showError(String message) {
    if (mounted && !_accepted && message != _error) {
      setState(() => _error = message);
    }
  }

  void _scan(BarcodeCapture capture) {
    for (final code in capture.barcodes) {
      if (code.format == BarcodeFormat.qrCode && _accept(code.rawValue)) return;
    }
    if (capture.barcodes.isNotEmpty) {
      _showError(
        context.tr(
          '此二维码没有有效的续看记录。',
          '此 QR Code 沒有有效的續看紀錄。',
          'This QR code has no valid playback position.',
        ),
      );
    }
  }

  Future<void> _paste() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted || _mode != _ReceiveMode.link) return;
      final raw = data?.text?.trim();
      if (raw != null && raw.isNotEmpty && raw.length <= 2048) {
        _linkInput.text = raw;
      }
      if (!_accept(raw)) {
        _showError(
          context.tr(
            '剪贴板中没有有效的续看链接。',
            '剪貼簿中沒有有效的續看連結。',
            'The clipboard has no valid playback link.',
          ),
        );
      }
    } on PlatformException {
      if (mounted) {
        _showError(
          context.tr('无法读取剪贴板。', '無法讀取剪貼簿。', 'Could not read the clipboard.'),
        );
      }
    }
  }

  void _openLink(String raw) {
    if (!_accept(raw)) {
      _showError(
        context.tr(
          '这个链接无法用于续看。',
          '這個連結無法用於續看。',
          'Could not resume playback from this link.',
        ),
      );
    }
  }

  Future<void> _receive() async {
    _selectMode(_ReceiveMode.nfc);
    final revision = ++_receiveRevision;
    final payload = await _nfcCall<String>('receive');
    if (!mounted || _accepted || revision != _receiveRevision) return;
    if (!_accept(payload)) {
      _selectMode(_ReceiveMode.choose);
      _showError(
        context.tr(
          '未收到续看记录，请靠近后重试。',
          '未收到續看紀錄，請靠近後重試。',
          'No playback position received. Bring the devices closer and try again.',
        ),
      );
    }
  }

  Widget _camera(BuildContext context) => ClipRRect(
    borderRadius: TheaterCorners.panel,
    child: SizedBox(
      height: 216,
      child: MobileScanner(
        onDetect: _scan,
        overlayBuilder: (context, _) => IgnorePointer(
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.fromBorderSide(
                  BorderSide(
                    color: Theme.of(context).colorScheme.onMedia,
                    width: 2,
                  ),
                ),
                borderRadius: TheaterCorners.panel,
              ),
              child: const SizedBox.square(dimension: 144),
            ),
          ),
        ),
        errorBuilder: (context, error) => Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              error.errorCode == MobileScannerErrorCode.permissionDenied
                  ? context.tr(
                      '请允许相机访问，或改用续看链接。',
                      '請允許相機存取，或改用續看連結。',
                      'Allow camera access or use a playback link.',
                    )
                  : context.tr(
                      '无法打开相机，请改用续看链接。',
                      '無法開啟相機，請改用續看連結。',
                      'Could not open the camera. Use a playback link instead.',
                    ),
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
    ),
  );

  @override
  void dispose() {
    if (_mode == _ReceiveMode.nfc) unawaited(_nfcCall<void>('stopReceiving'));
    _linkInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
    children: [
      _HandoffHeading(
        title: context.tr('接收续看进度', '接收續看進度', 'Receive playback progress'),
        action: context.tr('分享', '分享', 'Share'),
        onAction: widget.onShare,
      ),
      const SizedBox(height: 12),
      if (_mode == _ReceiveMode.camera) ...[
        _camera(context),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => _selectMode(_ReceiveMode.choose),
          child: Text(context.tr('其他接收方式', '其他接收方式', 'Other ways to receive')),
        ),
      ] else if (_mode == _ReceiveMode.nfc) ...[
        _HandoffCard(
          child: Column(
            children: [
              const Icon(Icons.nfc_rounded, size: 32),
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  context.tr(
                    '将两台设备的背面靠近',
                    '將兩台裝置的背面靠近',
                    'Bring the backs of both devices together',
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => _selectMode(_ReceiveMode.choose),
                child: Text(context.tr('取消接收', '取消接收', 'Cancel receiving')),
              ),
            ],
          ),
        ),
      ] else if (_mode == _ReceiveMode.link) ...[
        TextField(
          controller: _linkInput,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          autocorrect: false,
          enableSuggestions: false,
          inputFormatters: [LengthLimitingTextInputFormatter(2048)],
          decoration: InputDecoration(
            labelText: context.tr('续看链接', '續看連結', 'Playback link'),
            prefixIcon: const Icon(Icons.link_rounded),
            border: const OutlineInputBorder(),
            errorText: _error,
          ),
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: _openLink,
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              onPressed: () => _openLink(_linkInput.text),
              child: Text(context.tr('继续播放', '繼續播放', 'Resume playback')),
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.content_paste_rounded),
              onPressed: _paste,
              label: Text(context.tr('粘贴链接', '貼上連結', 'Paste link')),
            ),
            if (_canScan)
              TextButton(
                onPressed: () => _selectMode(_ReceiveMode.choose),
                child: Text(
                  context.tr('其他接收方式', '其他接收方式', 'Other ways to receive'),
                ),
              ),
          ],
        ),
      ] else
        _HandoffCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton.icon(
                icon: const Icon(Icons.qr_code_scanner_rounded),
                label: Text(context.tr('扫描二维码', '掃描 QR Code', 'Scan QR code')),
                onPressed: () => _selectMode(_ReceiveMode.camera),
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (_canReceive)
                    OutlinedButton.icon(
                      icon: const Icon(Icons.nfc_rounded),
                      label: Text(
                        context.tr('NFC 接收', 'NFC 接收', 'Receive via NFC'),
                      ),
                      onPressed: _receive,
                    ),
                  TextButton.icon(
                    icon: const Icon(Icons.link_rounded),
                    label: Text(context.tr('使用链接', '使用連結', 'Use link')),
                    onPressed: () => _selectMode(_ReceiveMode.link),
                  ),
                ],
              ),
            ],
          ),
        ),
      if (_mode != _ReceiveMode.link && _error != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Semantics(
            liveRegion: true,
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ),
    ],
  );
}
