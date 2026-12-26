import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'design.dart';
import 'device_access_settings.dart';
import 'updates/about.dart';

enum AppLanguage {
  system('system', null),
  simplified('Hans', hans),
  traditional('Hant', hant),
  english('en', Locale('en'));

  const AppLanguage(this.key, this.locale);

  final String key;
  final Locale? locale;

  static AppLanguage fromKey(String? key) =>
      values.where((language) => language.key == key).firstOrNull ?? system;
}

class Preferences extends ChangeNotifier {
  Preferences(this.disk);
  final SharedPreferencesAsync disk;
  AppLanguage language = AppLanguage.system;
  AppTypography typography = AppTypography.bundled;
  Glass glass = Glass.blur;
  Palette palette = Palette.dynamic;
  int columns = 2;
  static const playbackRates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  double playbackRate = 1;
  Future<void> _writes = Future.value();
  bool allowSmallWindow = true;
  Future<void> restore() async {
    language = AppLanguage.fromKey(await disk.getString('language'));
    typography = await disk.getString('typography') == AppTypography.system.name
        ? AppTypography.system
        : AppTypography.bundled;
    columns = await disk.getString('columns') == '1' ? 1 : 2;
    final rate = double.tryParse(await disk.getString('playbackRate') ?? '');
    playbackRate = playbackRates.contains(rate) ? rate! : 1;
    allowSmallWindow = await disk.getString('allowSmallWindow') != 'false';
    final g = await disk.getString('glass'),
        p = await disk.getString('palette');
    glass = Glass.values.where((v) => v.name == g).firstOrNull ?? Glass.blur;
    palette =
        Palette.values.where((v) => v.name == p).firstOrNull ?? Palette.dynamic;
  }

  Future<void> save(String key, String value) async {
    if (key == 'playbackRate') {
      final rate = double.tryParse(value);
      if (!playbackRates.contains(rate)) throw ArgumentError.value(value, key);
      playbackRate = rate!;
      notifyListeners();
      return _write(key, value);
    }
    await _write(key, value);
    switch (key) {
      case 'columns':
        columns = value == '1' ? 1 : 2;
      case 'allowSmallWindow':
        allowSmallWindow = value != 'false';
      case 'language':
        language = AppLanguage.fromKey(value);
      case 'typography':
        typography = AppTypography.values.byName(value);
      case 'glass':
        glass = Glass.values.byName(value);
      case 'palette':
        palette = Palette.values.byName(value);
    }
    notifyListeners();
  }

  Future<void> _write(String key, String value) {
    final write = _writes.then((_) => disk.setString(key, value));
    _writes = write.catchError((Object _) {});
    return write;
  }
}

extension PreferenceAction on BuildContext {
  Future<void> choosePreference(
    Preferences preferences,
    String key,
    String value,
  ) async {
    try {
      await preferences.save(key, value);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(this).showSnackBar(
          SnackBar(
            content: Text(tr('设置保存失败', '設定儲存失敗', 'Could not save the setting')),
          ),
        );
      }
    }
  }
}

class Settings extends StatefulWidget {
  const Settings(
    this.preferences, {
    super.key,
    required this.bottomInset,
    required this.onClearCache,
  });

  final double bottomInset;
  final Preferences preferences;
  final Future<void> Function() onClearCache;

  @override
  State<Settings> createState() => _SettingsState();
}

class _SettingsState extends State<Settings> {
  bool _clearingCache = false;
  Preferences get preferences => widget.preferences;

  Future<void> _clearCache() async {
    setState(() => _clearingCache = true);
    var cleared = false;
    try {
      await widget.onClearCache();
      PaintingBinding.instance.imageCache.clear();
      cleared = true;
    } catch (_) {
      // The status message below lets the viewer retry the cleanup.
    } finally {
      if (mounted) {
        setState(() => _clearingCache = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              cleared
                  ? context.tr('已清理缓存', '已清理快取', 'Cache cleared')
                  : context.tr(
                      '缓存清理失败，请重试',
                      '快取清理失敗，請重試',
                      'Could not clear the cache',
                    ),
            ),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: preferences,
    builder: (context, _) {
      Widget setting(
        IconData icon,
        String title,
        String key,
        String selected,
        Map<String, String> values,
      ) => ListTile(
        leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
        title: Text(title),
        subtitle: Text(values[selected] ?? values.values.first),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () async {
          var draft = selected;
          final choice = await showDialog<String>(
            context: context,
            animationStyle: TheaterMotion.panel(context),
            builder: (ctx) => StatefulBuilder(
              builder: (context, setState) => AlertDialog(
                title: Text(title),
                scrollable: true,
                contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
                content: RadioGroup<String>(
                  groupValue: draft,
                  onChanged: (value) {
                    if (value != null) setState(() => draft = value);
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final option in values.entries)
                        RadioListTile<String>(
                          value: option.key,
                          title: Text(option.value),
                          selected: draft == option.key,
                          controlAffinity: ListTileControlAffinity.trailing,
                        ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(context.tr('取消', '取消', 'Cancel')),
                  ),
                  FilledButton(
                    onPressed: draft == selected
                        ? null
                        : () => Navigator.pop(ctx, draft),
                    child: Text(context.tr('应用', '套用', 'Apply')),
                  ),
                ],
              ),
            ),
          );
          if (choice != null && choice != selected && context.mounted) {
            selectionFeedback();
            await context.choosePreference(preferences, key, choice);
          }
        },
      );
      Widget section(String title, List<Widget> rows) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 16, 12, 8),
            child: Text(
              title,
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
          ),
          Card.filled(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final (index, row) in rows.indexed) ...[
                  if (index > 0)
                    const Divider(height: 1, indent: 56, endIndent: 16),
                  row,
                ],
              ],
            ),
          ),
        ],
      );
      return Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          automaticallyImplyLeading: false,
          title: Text(context.tr('设置', '設定', 'Settings')),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: EdgeInsets.fromLTRB(24, 24, 24, widget.bottomInset),
              children: [
                const AboutEntry(),
                section(context.tr('浏览', '瀏覽', 'Browsing'), [
                  setting(
                    Icons.dashboard_customize_outlined,
                    context.tr('剧场布局', '劇場佈局', 'Theater layout'),
                    'columns',
                    '${preferences.columns}',
                    {
                      '1': context.tr('一列', '一列', 'One column'),
                      '2': context.tr('两列', '兩列', 'Two columns'),
                    },
                  ),
                ]),
                section(context.tr('存储', '儲存空間', 'Storage'), [
                  ListTile(
                    enabled: !_clearingCache,
                    leading: Icon(
                      Icons.cleaning_services_outlined,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    title: Text(context.tr('清理缓存', '清理快取', 'Clear cache')),
                    subtitle: Text(
                      context.tr(
                        '每 7 天自动清理，保留下载、收藏和观看记录',
                        '每 7 天自動清理，保留下載、收藏和觀看記錄',
                        'Clears every 7 days. Keeps downloads, favorites and history.',
                      ),
                    ),
                    trailing: _clearingCache
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : null,
                    onTap: _clearingCache ? null : _clearCache,
                  ),
                ]),
                section(context.tr('语言与字体', '語言與字體', 'Language and fonts'), [
                  setting(
                    Icons.translate_rounded,
                    context.tr('界面语言', '介面語言', 'Interface language'),
                    'language',
                    preferences.language.key,
                    {
                      AppLanguage.system.key: context.tr(
                        '跟随系统',
                        '跟隨系統',
                        'System default',
                      ),
                      AppLanguage.simplified.key: '简体中文',
                      AppLanguage.traditional.key: '繁體中文',
                      AppLanguage.english.key: 'English',
                    },
                  ),
                  setting(
                    Icons.text_fields_rounded,
                    context.tr('界面字体', '介面字體', 'Interface font'),
                    'typography',
                    preferences.typography.name,
                    {
                      AppTypography.bundled.name:
                          'Google Sans / HarmonyOS Sans',
                      AppTypography.system.name: context.tr(
                        '系统字体',
                        '系統字體',
                        'System font',
                      ),
                    },
                  ),
                ]),
                section(context.tr('外观', '外觀', 'Appearance'), [
                  setting(
                    Icons.palette_outlined,
                    context.tr('主题配色', '主題配色', 'Color theme'),
                    'palette',
                    preferences.palette.name,
                    {
                      'dynamic': context.tr(
                        '系统动态色',
                        '系統動態色',
                        'System dynamic color',
                      ),
                      'monet': 'Monet',
                      'amoled': 'AMOLED Monet',
                    },
                  ),
                  setting(
                    Icons.layers_outlined,
                    context.tr('导航栏材质', '導覽列材質', 'Navigation bar style'),
                    'glass',
                    preferences.glass.name,
                    {
                      'solid': context.tr('原色', '原色', 'Solid'),
                      'blur': context.tr('高斯模糊', '高斯模糊', 'Blur'),
                      'liquid': 'Liquid Glass',
                      'aero': 'Aero Glass',
                    },
                  ),
                ]),
                if (hasDeviceAccessSettings)
                  section(
                    context.tr('权限与功能', '權限與功能', 'Permissions and features'),
                    [
                      DeviceAccessSettings(
                        allowSmallWindow: preferences.allowSmallWindow,
                        onSmallWindowChanged: (enabled) =>
                            context.choosePreference(
                              preferences,
                              'allowSmallWindow',
                              enabled.toString(),
                            ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
