import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'design.dart';
import 'playback_window.dart';

bool get hasDeviceAccessSettings =>
    androidVideo || !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

class DeviceAccessSettings extends StatefulWidget {
  const DeviceAccessSettings({
    super.key,
    required this.allowSmallWindow,
    required this.onSmallWindowChanged,
  });

  final bool allowSmallWindow;
  final Future<void> Function(bool) onSmallWindowChanged;

  @override
  State<DeviceAccessSettings> createState() => _DeviceAccessSettingsState();
}

class _DeviceAccessSettingsState extends State<DeviceAccessSettings> {
  late final AppLifecycleListener _lifecycle;
  late Future<({bool supported, bool? allowed})> _access = _readAccess();
  bool _saving = false;
  bool _openingSettings = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<({bool supported, bool? allowed})> _readAccess() async {
    if (androidVideo && await supportsSmallWindow()) {
      return (supported: true, allowed: await smallWindowAllowed());
    }
    return (supported: false, allowed: null);
  }

  void _refresh() {
    final access = _readAccess();
    setState(() {
      _access = access;
    });
  }

  Future<void> _changeSmallWindow(bool enabled) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await widget.onSmallWindowChanged(enabled);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openSettings({bool pictureInPicture = false}) async {
    if (_openingSettings) return;
    _openingSettings = true;
    var opened = false;
    try {
      opened = androidVideo
          ? await displayChannel.invokeMethod<bool>(
                  'openAppSettings',
                  pictureInPicture,
                ) ==
                true
          : await launchUrl(
              Uri(scheme: 'app-settings'),
              mode: LaunchMode.externalApplication,
            );
    } on PlatformException {
      // Report the failed handoff once even if the platform threw.
    } finally {
      _openingSettings = false;
    }
    if (mounted && !opened) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              '无法打开系统设置',
              '無法開啟系統設定',
              'Could not open system settings',
            ),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _access,
    builder: (context, snapshot) {
      final access = snapshot.data;
      return Column(
        children: [
          if (access?.supported == true) ...[
            SwitchListTile(
              secondary: const Icon(Icons.picture_in_picture_alt_outlined),
              title: Text(
                context.tr(
                  '显示小窗播放入口',
                  '顯示小窗播放入口',
                  'Show picture-in-picture controls',
                ),
              ),
              value: widget.allowSmallWindow,
              onChanged: _saving ? null : _changeSmallWindow,
            ),
            const Divider(height: 1, indent: 56, endIndent: 16),
            ListTile(
              leading: const Icon(Icons.settings_overscan_outlined),
              title: Text(
                context.tr(
                  '系统画中画授权',
                  '系統子母畫面授權',
                  'Picture-in-picture permission',
                ),
              ),
              subtitle: Text(switch (access?.allowed) {
                true => context.tr('已允许', '已允許', 'Allowed'),
                false => context.tr('未允许', '未允許', 'Denied'),
                null => context.tr(
                  '在系统设置中查看',
                  '在系統設定中查看',
                  'Open system settings',
                ),
              }),
              trailing: const Icon(Icons.open_in_new_rounded),
              onTap: () => _openSettings(pictureInPicture: true),
            ),
            const Divider(height: 1, indent: 56, endIndent: 16),
          ],
          ListTile(
            leading: const Icon(Icons.admin_panel_settings_outlined),
            title: Text(context.tr('系统应用权限', '系統 App 權限', 'App permissions')),
            subtitle: Text(
              context.tr(
                '查看并管理此应用可用的权限',
                '查看並管理此 App 可用的權限',
                'View and manage permissions for this app',
              ),
            ),
            trailing: const Icon(Icons.open_in_new_rounded),
            onTap: _openSettings,
          ),
        ],
      );
    },
  );
}
