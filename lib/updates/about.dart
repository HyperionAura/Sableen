import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design.dart';
import 'controller.dart';
import 'release.dart';

class UpdateScope extends InheritedNotifier<UpdateController> {
  const UpdateScope({super.key, required super.notifier, required super.child});

  static UpdateController? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<UpdateScope>()?.notifier;
}

class SettingsIcon extends StatelessWidget {
  const SettingsIcon(this.icon, {super.key});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final available = UpdateScope.of(context)?.release != null;
    return Badge(
      isLabelVisible: available,
      smallSize: 8,
      child: Icon(
        icon,
        semanticLabel: available
            ? context.tr('有新版本', '有新版本', 'Update available')
            : null,
      ),
    );
  }
}

String _title(BuildContext context) =>
    context.tr('关于软件', '關於軟體', 'About Sableen');

class AboutEntry extends StatelessWidget {
  const AboutEntry({super.key});

  @override
  Widget build(BuildContext context) {
    final updates = UpdateScope.of(context);
    if (updates == null) return const SizedBox.shrink();
    final latest = updates.release;
    return Card.filled(
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: const _Logo(40),
        title: Text(_title(context)),
        subtitle: Text(
          latest == null
              ? 'Sableen ${updates.current}'
              : '${context.tr('发现新版本', '發現新版本', 'Update available')}  ${latest.version}',
          style: latest == null
              ? null
              : TextStyle(color: Theme.of(context).colorScheme.primary),
        ),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => AboutPage(updates: updates)),
        ),
      ),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo(this.size);
  final double size;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(size * .24),
    child: Image.asset(
      'assets/brand/sableen.png',
      width: size,
      height: size,
      excludeFromSemantics: true,
    ),
  );
}

class AboutPage extends StatelessWidget {
  const AboutPage({super.key, required this.updates});
  final UpdateController updates;

  Future<void> _open(BuildContext context, Uri link) async {
    try {
      if (await launchUrl(
        link,
        mode: LaunchMode.externalApplication,
        webOnlyWindowName: updates.target == UpdateTarget.harmony
            ? '_self'
            : '_blank',
      )) {
        return;
      }
    } catch (_) {
      // Some systems do not have an external browser.
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('无法打开链接', '無法開啟連結', 'Could not open link')),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget link(IconData icon, String label, String url) => ListTile(
      leading: Icon(icon),
      title: Text(label),
      trailing: const Icon(Icons.open_in_new_rounded, size: 18),
      onTap: () => _open(context, Uri.parse(url)),
    );
    return Scaffold(
      appBar: AppBar(title: Text(_title(context))),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 656),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
              children: [
                const Center(child: _Logo(80)),
                const SizedBox(height: 12),
                Text(
                  'Sableen',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.headlineMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  [
                    updates.current,
                    updates.target.label,
                  ].where((value) => value.isNotEmpty).join('  ·  '),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 20),
                ListenableBuilder(
                  listenable: updates,
                  builder: (context, _) =>
                      _UpdateCard(updates, (uri) => _open(context, uri)),
                ),
                const SizedBox(height: 12),
                Card.outlined(
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      link(
                        Icons.code_rounded,
                        context.tr('项目主页', '專案首頁', 'Project on GitHub'),
                        repository,
                      ),
                      link(
                        Icons.history_rounded,
                        context.tr('版本记录', '版本紀錄', 'Release history'),
                        '$repository/releases',
                      ),
                      link(
                        Icons.bug_report_outlined,
                        context.tr('反馈问题', '回報問題', 'Report an issue'),
                        '$repository/issues',
                      ),
                      ListTile(
                        leading: const Icon(Icons.description_outlined),
                        title: Text(
                          context.tr(
                            '软件与第三方许可',
                            '軟體與第三方授權',
                            'Software and third-party licenses',
                          ),
                        ),
                        subtitle: const Text('PolyForm Noncommercial 1.0.0'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => showLicensePage(
                          context: context,
                          applicationName: 'Sableen',
                          applicationVersion: updates.current,
                          applicationIcon: const _Logo(48),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    context.tr(
                      'Sableen 是独立开发的短剧与漫剧播放器，与红果短剧及其运营方无隶属关系。收藏和观看进度保存在本机。自动检查更新时，应用会向 GitHub 请求公开发行信息。',
                      'Sableen 是獨立開發的短劇與漫劇播放器，與紅果短劇及其營運方無隸屬關係。收藏和觀看進度儲存在本機。自動檢查更新時，應用程式會向 GitHub 請求公開發行資訊。',
                      'Sableen is an independent player for short dramas and comics, unaffiliated with Hongguo. Favorites and progress stay on this device. Automatic update checks request public release information from GitHub.',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _UpdateCard extends StatelessWidget {
  const _UpdateCard(this.updates, this.openPage);
  final UpdateController updates;
  final ValueChanged<Uri> openPage;

  String _status(BuildContext context) {
    final tr = context.tr;
    return switch (updates.stage) {
      UpdateStage.idle => tr('软件更新', '軟體更新', 'Software update'),
      UpdateStage.current =>
        updates.target == UpdateTarget.harmony
            ? tr('GitHub 暂无新版本', 'GitHub 暫無新版本', 'No newer release on GitHub')
            : tr('已是最新版本', '已是最新版本', 'Up to date'),
      UpdateStage.checking => tr('正在检查更新…', '正在檢查更新…', 'Checking for updates…'),
      UpdateStage.available =>
        updates.target == UpdateTarget.harmony
            ? '${tr('GitHub 新版本', 'GitHub 新版本', 'New on GitHub')}  ${updates.release!.version}'
            : '${tr('发现新版本', '發現新版本', 'New version')}  ${updates.release!.version}',
      UpdateStage.downloading =>
        updates.progress == 1
            ? tr('正在校验…', '正在驗證…', 'Verifying…')
            : '${tr('正在下载', '正在下載', 'Downloading')}  ${(updates.progress * 100).floor()}%',
      UpdateStage.ready => tr('安装包已校验', '安裝套件已驗證', 'Download verified'),
      UpdateStage.opening => tr('正在准备更新…', '正在準備更新…', 'Preparing update…'),
      UpdateStage.opened =>
        updates.target == UpdateTarget.macos
            ? tr(
                '解压后将应用移入“应用程序”',
                '解壓縮後將 App 移入「應用程式」',
                'Unzip and move Sableen to Applications',
              )
            : tr(
                '请在系统安装器中完成更新',
                '請在系統安裝程式中完成更新',
                'Finish updating in the system installer',
              ),
    };
  }

  String _failure(BuildContext context, UpdateFailure failure) {
    final tr = context.tr;
    return switch (failure) {
      UpdateFailure.network => tr(
        '无法连接 GitHub，请检查网络后重试。',
        '無法連線到 GitHub，請檢查網路後重試。',
        'Could not reach GitHub. Check your connection and retry.',
      ),
      UpdateFailure.rateLimited => tr(
        'GitHub 暂时限制了请求，请稍后再试。',
        'GitHub 暫時限制了請求，請稍後再試。',
        'GitHub is limiting requests. Try again later.',
      ),
      UpdateFailure.invalidRelease => tr(
        '发行信息异常，已停止更新。',
        '發行資訊異常，已停止更新。',
        'Invalid release information. Update stopped.',
      ),
      UpdateFailure.integrity => tr(
        '文件大小或 SHA-256 不符，请重新下载。',
        '檔案大小或 SHA-256 不符，請重新下載。',
        'Size or SHA-256 mismatch. Download again.',
      ),
      UpdateFailure.storage => tr(
        '写入失败，请检查剩余空间。',
        '寫入失敗，請檢查剩餘空間。',
        'Could not save the file. Check available storage.',
      ),
      UpdateFailure.installer => tr(
        '无法打开安装包，请检查系统安装器。',
        '無法開啟安裝套件，請檢查系統安裝程式。',
        'Could not open the package. Check your system installer.',
      ),
      UpdateFailure.signature => tr(
        '包名、版本或签名不兼容。请使用与当前安装来源一致的版本。',
        '套件名稱、版本或簽章不相容。請使用與目前安裝來源一致的版本。',
        'Package, version or signature mismatch. Use the same distributor as your current installation.',
      ),
      UpdateFailure.permission => tr(
        '请在系统设置中允许此来源安装应用，返回后再次点安装。',
        '請在系統設定中允許此來源安裝應用程式，返回後再點安裝。',
        'Allow installs from this source in system settings, then tap Install again.',
      ),
      UpdateFailure.deployment => tr(
        '当前站点尚未部署可用更新，请稍后再试。',
        '目前網站尚未部署可用更新，請稍後再試。',
        'No update is ready on this site. Try again later.',
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tr = context.tr;
    final release = updates.release;
    final stage = updates.stage;
    final asset = release?.asset;
    final checked = updates.checkedAt;
    final locale = MaterialLocalizations.of(context);
    final harmony = updates.target == UpdateTarget.harmony;
    final web = updates.target == UpdateTarget.web;
    return Card.filled(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_status(context), style: theme.textTheme.titleLarge),
            if (checked != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '${tr('上次检查', '上次檢查', 'Last checked')}  ${locale.formatShortDate(checked)} ${locale.formatTimeOfDay(TimeOfDay.fromDateTime(checked))}',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (release != null) ...[
              const SizedBox(height: 12),
              if (asset != null)
                Text(
                  '${asset.name}  ·  ${(asset.size / 1048576).toStringAsFixed(1)} MiB',
                  style: theme.textTheme.bodyMedium,
                )
              else if (!web && !harmony)
                Text(
                  tr(
                    '该版本未提供适用的安装包。',
                    '此版本未提供適用的安裝套件。',
                    'This release has no package for this device.',
                  ),
                ),
              if (release.notes.isNotEmpty)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(tr('发行说明', '發行說明', 'Release notes')),
                  children: [
                    SelectableText(release.notes),
                    TextButton.icon(
                      onPressed: () => openPage(release.page),
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      label: Text(tr('查看此版本', '檢視此版本', 'View this release')),
                    ),
                  ],
                ),
            ],
            if (harmony)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  tr(
                    '鸿蒙版通过应用市场更新，上架时间可能与 GitHub 不同。',
                    '鴻蒙版透過應用程式市場更新，上架時間可能與 GitHub 不同。',
                    'HarmonyOS updates come from AppGallery and may arrive at a different time.',
                  ),
                ),
              ),
            if (updates.error case final failure?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _failure(context, failure),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            const SizedBox(height: 12),
            if (updates.busy) ...[
              LinearProgressIndicator(
                value: stage == UpdateStage.downloading
                    ? updates.progress
                    : null,
              ),
              if (stage == UpdateStage.downloading)
                TextButton(
                  onPressed: updates.cancel,
                  child: Text(tr('取消下载', '取消下載', 'Cancel download')),
                ),
            ] else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (asset != null && stage == UpdateStage.available)
                    FilledButton.icon(
                      onPressed: updates.download,
                      icon: const Icon(Icons.download_rounded),
                      label: Text(tr('下载更新', '下載更新', 'Download update')),
                    ),
                  if (stage == UpdateStage.ready || stage == UpdateStage.opened)
                    FilledButton(
                      onPressed: updates.install,
                      child: Text(
                        updates.target == UpdateTarget.macos
                            ? tr('在访达中显示', '在 Finder 中顯示', 'Show in Finder')
                            : tr('安装更新', '安裝更新', 'Install update'),
                      ),
                    ),
                  if (harmony || (web && release != null))
                    FilledButton(
                      onPressed: updates.install,
                      child: Text(
                        harmony
                            ? tr('检查应用市场', '檢查應用程式市場', 'Check AppGallery')
                            : tr('更新并刷新', '更新並重新整理', 'Update and reload'),
                      ),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: updates.check,
                    icon: const Icon(Icons.refresh_rounded),
                    label: Text(
                      harmony
                          ? tr('检查 GitHub', '檢查 GitHub', 'Check GitHub')
                          : tr('检查更新', '檢查更新', 'Check for updates'),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
