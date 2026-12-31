<p align="center"><img src="assets/brand/sableen.png" width="76" alt="Sableen"></p>
<h1 align="center">Sableen 红果剧场</h1>
<p align="center">短剧与漫剧播放器 · Flutter + Rust · 1.0.8</p>
<p align="center"><a href="README_EN.md">English</a> · <a href="https://github.com/HyperionAura/Sableen/releases">下载安装</a> · <a href="docs/development.md">开发指南</a> · <a href="docs/development.md#android-预缓冲测量">真机实测</a></p>

Sableen 支持以访客身份浏览红果短剧和漫剧。打开应用即可看一部推荐作品，也可以按剧名或题材搜索，从上次看到的那一集继续。收藏、观看进度、推荐偏好和搜索记录保存在本机。

<p align="center">
  <a href="docs/screenshots/android-theater.webp"><img src="docs/screenshots/android-theater.webp" width="264" alt="Android 剧场的频道、搜索框和双列海报"></a>
  <a href="docs/screenshots/android-playback.webp"><img src="docs/screenshots/android-playback.webp" width="264" alt="Android 播放器显示当前分集、540P 和播放进度"></a>
  <a href="docs/screenshots/android-quality.webp"><img src="docs/screenshots/android-quality.webp" width="264" alt="清晰度面板显示实际像素尺寸，540P 已选中"></a>
</p>

## 开始观看

1. **找剧**　启动推荐在加载时和开场前 10 秒支持上滑换剧。点「剧场」浏览每日推荐、红果短剧和红果漫剧。长按海报查看简介，下拉刷新榜单。
2. **选集**　点「选集」查看集序、季度、发行版本和观看进度。开场推荐结束后，上下滑动切集，连续滑动以最后一次选择为准。播完一集后按发行顺序接播。
3. **调画质**　点竖屏右上角或横屏底栏的分辨率。多档片源默认优先 **540P**，按画面短边计算，竖版 540×960 和横版 960×540 都属于这一档。手动选择在本次播放中沿用，切换时保留进度、倍速和暂停状态。新片源准备失败时继续播放原片源。

「猜你喜欢」默认每 5 部推荐 **4 部漫剧、1 部短剧**。同一系列只选一季，再按观看时长、收藏、近期曝光和快速划过的记录调整顺序。候选不足一组时展示现有作品。两个独立频道保留完整列表。推荐每天更新，返回剧场时保留浏览位置。点「播放推荐」可重新随机抽取首播作品。[推荐规则](docs/development.md#首页推荐) · [接力与续看](docs/development.md#启动推荐与跨设备续看)

<details>
<summary>查看更多 Android 截图 · 漫剧、分集导航与设置</summary>
<p align="center">
  <a href="docs/screenshots/android-animation.webp"><img src="docs/screenshots/android-animation.webp" width="264" alt="红果漫剧频道中的作品海报与标题"></a>
  <a href="docs/screenshots/android-episodes.webp"><img src="docs/screenshots/android-episodes.webp" width="264" alt="选集面板中的分集范围和当前集"></a>
  <a href="docs/screenshots/android-settings.webp"><img src="docs/screenshots/android-settings.webp" width="264" alt="Android 设置中的界面选项"></a>
</p>
</details>

### 缓冲与播放恢复

播放器优先为当前集留足缓冲，再准备后面三集。符合条件的上一集会保留，方便回划。播放到一半时，后三集的片头预取目标依次为 30%、20%、10%。播放到 80% 时提高到 50%、40%、30%。实际进度取决于网速和片源。预取不会额外启动视频解码器。

| 看到的情况 | 播放器怎样处理 |
| --- | --- |
| 首集显示 360P | 部分官网视频只提供 360P。多档片源缺少 540P 时，优先使用最接近的较低档。若全部更高，选最低可用档。 |
| 画面停住，缓冲条仍在走 | 播放器分别检查进度和缓冲。确认停滞后从原进度重开，最多两次。Android 在没有画面或第二次恢复时可临时降低一档。 |
| 画面提示「正在重新加载」 | 取址返回空响应时，播放器默认等待 **5 秒**，自动重试一次。恢复期间不弹错误面板，也不显示倒计时。服务端指定更长的 `Retry-After` 时以它为准。超过两分钟的等待交给手动重试。暂停、切集或退出会取消等待。 |
| 能选集，却没有播放地址 | 分集目录和视频由片方分别提供。客户端只使用身份核对通过的同集片源。点「在红果官网查看本集」可打开对应页面，无法确认分集时提供剧目页。部分内容需要红果 App。 |

内置目录包含 [20 部短剧、1,596 个分集条目](assets/catalogs/hongguo.json) 和 [20 部漫剧、6,804 个分集条目](assets/catalogs/comic.json)。可播放范围随片方发布情况变化。原生端另收录 [FlickReels 公开版本](assets/publishers/flickreels.json)，《少夫人来自东北3》第 1–12 集及《十八岁太奶奶驾到，重整家族荣耀第五部》第 1–19 集。红果随机播放测试排除这些版本。

## 桌面与跨设备使用

<p align="center"><img src="docs/screenshots/windows-theater.webp" width="960" alt="Windows 剧场的频道、搜索和作品卡片"></p>

| Windows 全屏播放 | 宽屏选集 |
| :---: | :---: |
| <img src="docs/screenshots/windows-playback.webp" width="480" alt="Windows 播放竖屏短剧时的底部控制栏"> | <img src="docs/screenshots/windows-episodes.webp" width="480" alt="Windows 播放器右侧展开分集列表"> |

9:16 竖屏短剧默认等比居中，宽屏上的控件靠近画面。手机、平板和电脑都支持点按画面中部的左侧快退 5 秒、右侧快进 5 秒，点正中播放或暂停。接入键盘后，`↑`、`↓` 始终按集序切换，开场推荐期间也适用。

| 操作 | 快捷键 |
| --- | --- |
| 播放或暂停 | `Space` / `K` |
| 上一集、下一集 | `↑` / `↓` 或 `Page Up` / `Page Down` |
| 快退、快进 5 秒 | `←` / `→` |
| 全屏、选集、显示或隐藏控件 | `F`、`J`、`C` |

- **接力续看**　点分享图标，复制接力链接或展示二维码。另一台设备可以扫码、粘贴链接，支持的手机还可用 NFC。接收端自行查找片源。分享链接包含剧目、分集和播放进度，请只发给信任的人。
- **下载与缓存**　可下载的文件通过长度和 SHA-256 校验后出现在「下载」页。部分加密文件播放时仍需联网获取许可。「设置 → 存储」可清理缓存。榜单、分集与图片缓存每 7 天自动清理，保留下载、收藏和历史。
- **界面**　支持简体中文、繁體中文、English 和跟随系统。可使用内置字体或系统字体，支持减少动态效果、画面比例、小窗和导入弹幕。剧名和简介保留发行方原文。

## 安装与构建

打开 **设置 → 关于软件**，可以查看当前版本、发行说明和软件许可，也能手动检查 GitHub 正式版。发现新版本时，设置图标会显示红点。点「下载更新」后，应用会核对文件大小和 SHA-256。校验通过后再点「安装更新」，由系统确认安装。旧版 `1.0.7+1` 没有更新入口，首次升级请从发行页下载安装。

从[发行页](https://github.com/HyperionAura/Sableen/releases)下载对应平台的安装包，并用同一版本的 `SHA256SUMS` 核对文件。`main` 通过构建和验收后自动发布。标签保留 Flutter 构建号，例如 `v1.0.7+1` 和 `v1.0.7+2` 对应两次独立发布。[发布规则](docs/development.md#稳定版发布)

| 平台 | 安装或运行方式 |
| --- | --- |
| Android 7.0 及以上 | 通用 APK 支持 ARM64、ARMv7 和 x86-64。覆盖安装要使用同一签名。 |
| HarmonyOS 5 及以上 | [构建独立 HAP](docs/development.md#harmonyos)。内置 ArkWeb 播放器，片源范围同 Web。真机需要鸿蒙签名，应用市场更新取决于上架状态。 |
| Windows x64 | 运行安装程序，按提示完成安装。 |
| Ubuntu 24.04 x64 | 使用系统软件安装器打开 DEB。 |
| macOS | 若该版本提供已公证的通用 ZIP，解压后将应用移入「应用程序」。支持 Apple 芯片和 Intel。 |
| Web | 将静态文件部署到 HTTPS 站点，离线功能需要 Service Worker。 |
| iOS | 可选的模拟器测试和无签名构建，真机安装前需要自行签名。 |

Web 版支持浏览器可直接播放的公开媒体、离线外壳和显式下载。原生端的部分按需片源在 Web 端不可用。清除站点数据也会移除浏览器中的下载。[Web 部署与浏览器测试](docs/development.md#web-部署)

从源码构建 ARM64 APK 需要 Flutter `3.50.2`、Dart `3.14.2`、Rust `1.99.1`、JDK 17 和 [Android 工具链](docs/development.md#android)。在仓库根目录运行下列命令。未配置 `android/key.properties` 时本机构建使用调试证书，覆盖安装要求签名一致。

```sh
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

## 验证与反馈

2026-12-26 在 PLK110（Android 17）上，从两部短剧和两部漫剧中各随机抽取一个非首集，排除 FlickReels。Profile 测试核对了分集身份、解码尺寸和播放进度。用 `1.0.7+1` ARM64 Release 复测同四集，均以 540P 播放到 21–25 秒。另复测了曾经取址失败的短剧第 26 集和[漫剧第 32 集](docs/screenshots/android-comic-playback.webp)。[查看四集真机截图](docs/screenshots/android-540p-sample.webp)

以下读数来自启用动态缓存和静默重试之前的两次构建。开发指南按 APK 摘要区分各轮测试。

- **自动接播**　首轮出现一张黑屏截图，随后换剧，原因未确定。第二轮 5 分钟内从第 26 集接到第 29 集，其中第 27、28 集从已保存的进度续播。第 300 秒时画面显示第 29 集 1:37。[四集连播截图](docs/screenshots/android-continuation.webp) · [两轮观察记录](docs/development.md#连播观察)
- **滑动与回收**　同一台手机连续滑动 20 次，五轮结束时进程 PSS 为 247.7–250.6 MiB。每 3 秒独立采样，最高读数为 264.7 MiB，退出播放器 7 秒后未见活动视频解码器。[原始采样数据](docs/measurements/plk110-1.0.7-stress.csv) · [内存曲线与测量方法](docs/development.md#连续滑动与内存回收)
- **退出与重开**　调整 Android 解码器退出顺序后，同一进程连续播放并退出 6 次。每次退出约 1 秒后，活动视频解码器均为零。系统仍记录图形缓冲释放警告。[新版真机截图](docs/screenshots/android-reopen.webp) · [测试记录和限制](docs/development.md#退出与重开)

`flutter analyze --no-pub` 检查静态问题，`flutter test --no-pub test` 覆盖清晰度选择、预取队列、重试和进度恢复。真机测试分别核对官网入口、播放会话、实际画面尺寸、进度与退出回收。复现故障时请附上机型、系统版本、剧名、集号、画质及卡住的时间点。请遮挡通知、二维码和带参数的媒体地址。

[构建与验收命令](docs/development.md#本地构建) · [Android 测量记录](docs/development.md#android-预缓冲测量) · [自动构建](.github/workflows/stable.yml) · [提交问题](https://github.com/HyperionAura/Sableen/issues)

## 许可

Sableen 是独立项目，与红果短剧及其运营主体无隶属、合作或背书关系。[项目许可证](LICENSE)适用于仓库代码。第三方内容和商标归相应权利人所有，使用须遵守适用法律、平台条款和授权范围。
