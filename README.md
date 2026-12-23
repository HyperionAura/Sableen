<p align="center"><img src="assets/brand/sableen.png" alt="Sableen" width="76"></p>
<h1 align="center">Sableen 红果剧场</h1>
<p align="center"><a href="README_EN.md">English</a> · <a href="https://github.com/blueokanna/Sableen/releases">发行版本</a> · <a href=".github/workflows/stable.yml">构建与发布工作流</a></p>

Sableen 是独立维护的跨平台短剧与漫剧客户端，支持游客浏览、搜索和播放。Flutter 负责界面与播放器交互，Rust 负责公开榜单与关键词检索、推荐排序、剧单和媒体校验。观看进度、收藏、最近搜索和界面偏好保存在本机。

<p align="center"><img src="docs/screenshots/windows-theater.webp" alt="Windows 剧场首页的三个推荐频道、搜索和双列作品卡片" width="960"></p>

## 界面预览

以下截图采集自本地编译的 Windows 与 Android 应用。

| Android 剧场 | 红果漫剧 | 界面设置 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/android-theater.webp" alt="Android 剧场的猜你喜欢频道与搜索栏" width="256"> | <img src="docs/screenshots/android-animation.webp" alt="Android 红果漫剧频道的双列推荐列表" width="256"> | <img src="docs/screenshots/android-settings.webp" alt="Android 布局、语言、主题与导航栏设置" width="256"> |

| 竖屏播放 | 清晰度选择 | 分集选择 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/android-playback.webp" alt="Android 竖屏播放器的横屏入口、选集和时间轴" width="256"> | <img src="docs/screenshots/android-quality.webp" alt="Android 播放器的五档清晰度和像素尺寸，当前选择 1080P" width="256"> | <img src="docs/screenshots/android-episodes.webp" alt="Android 选集面板的分集范围、续播进度和当前分集" width="256"> |

| Windows 竖屏播放 | 侧边选集 |
| :---: | :---: |
| <img src="docs/screenshots/windows-playback.webp" alt="Windows 全屏播放竖版短剧，底栏显示 1080P、倍速和时间轴" width="480"> | <img src="docs/screenshots/windows-episodes.webp" alt="Windows 宽屏播放器右侧的选集面板，显示分集范围、片源和续播进度" width="480"> |

## 功能与片库

| 功能 | 行为 |
| --- | --- |
| 启动推荐 | 打开应用即播放推荐作品的第 1 集。首播优先选择可播正片、近期未看过的作品和漫剧，再按实际观看与收藏匹配题材。加载期间或正片前 10 秒可上滑或点「换一部」，留在当前作品则按发行顺序接播。点顶部「剧场」浏览目录，点「播放推荐」重新开播。 |
| 剧场与搜索 | 短剧和漫剧分别按观看记录、题材和剧名推荐。海报下沿显示续看进度。从播放器返回时保留排序和浏览位置，点底部「剧场」回到顶部。榜单启动时加载一次，之后可点刷新按钮或下拉刷新。搜索先显示本机结果，再补充在线匹配项。 |
| 接力续看 | 点播放器的分享图标，展示续看二维码或复制链接。接收端在剧场或播放器打开接力入口，可扫码、输入链接，或在支持的手机上使用 NFC。从原集和分享时的进度继续播放。 |
| 选集与续播 | 按发行顺序接播下一集和下一季。系列结束后从题材或剧名相近的作品中选片，优先播放本轮未看过的作品。选集面板支持切换季度和发行版本。 |
| 滑动与预缓冲 | 上下滑动可预览剧名或集数。首次加载、切集和自动重试期间均可滑动切集，以最后一次选择为准。原生端在播放稳定后尝试预取上滑目标的片头。在线正片播放到 50% 时，按接播顺序预缓冲后续三集的前 30%、20%、10%。播放到 80% 时，目标升至 50%、40%、30%。实际覆盖时长取决于带宽、缓存上限和片源支持。 |
| 清晰度 | 点按竖屏右上角或横屏底栏的分辨率，查看本集可用的档位和像素尺寸。切换后保留进度、暂停状态和倍速。原生端红果按需播放默认使用最高档，后续分集沿用本次选择，缺档时优先选较低档。新片源准备失败时保留原片源。 |
| 播放控制 | 时间轴显示播放进度和片源提供的缓冲范围。倍速保存在设备上，换剧和重启后继续生效。临时加载故障会自动重试并恢复进度。支持拖动时间轴、调整画面比例、全屏、小窗及导入弹幕。 |
| 本机记录 | 历史卡片显示最近观看的集数和进度。观看进度按作品、版本和分集保存，最多保留 512 条分集记录和最近 10 条搜索。 |
| 离线下载 | 在下载面板选择分集，通过字节数和 SHA-256 校验后即可从「下载」页打开。原生客户端支持暂停、续传、备用地址重试，适用文件最多并行请求 8 个字节范围。Android 可离线续播已下载的 FlickReels 正片。 |

内置剧单收录 20 部短剧、1,596 个分集条目，以及 20 部漫剧、6,804 个分集条目。选集面板显示当前片源覆盖情况。[短剧剧单](assets/catalogs/hongguo.json) · [漫剧剧单](assets/catalogs/comic.json)

原生播放器收录以下 FlickReels 公开 HLS 正片。可用性取决于发行方，预告或片段会在选集面板中标明。[发行方片源记录](assets/publishers/flickreels.json)

| 作品 | 版本 | 内置正片范围 |
| --- | --- | --- |
| 少夫人来自东北3 | FlickReels | 第 1–12 集 |
| 十八岁太奶奶驾到，重整家族荣耀第五部 | FlickReels，发行方共列 103 集 | 第 1–19 集 |

### 播放快捷键

| 操作 | 输入 |
| --- | --- |
| 上一集、下一集 | `↑`、`↓`，或 `Page Up`、`Page Down`。触屏上下滑动，启动推荐的首集开场上滑可换剧。 |
| 播放、暂停 | `Space` 或 `K` |
| 快退、快进 10 秒 | `←`、`→` |
| 切换全屏 | `F` 或双击画面 |
| 打开、关闭选集 | `J` |
| 显示、隐藏播放控件 | `C`，或点按画面周围 |

## 界面与动效

剧场、选集和播放器共用 Material 3 Expressive 的配色、形状和动效。连续播放时底栏自动收起，暂停或点按画面可唤出操作。竖屏将选集和时间轴放在底部，宽窗口使用居中控制卡片。横版视频保留原始比例，手机竖屏时可从画面下方进入横屏。系统报告折叠铰链时，播放器和选集面板避开铰链区域。

播放控件和切集手势使用弹簧过渡。海报在剧场与播放器之间沿弧线衔接，常规切集和切档复用视频表面。界面遵循系统减少动态效果设置，Android 支持预测式返回。[布局与渲染实现](docs/development.md#搜索与播放布局) · [Android 真机测量](docs/development.md#android-真机测量)

设置中的「界面语言」支持跟随系统、简体中文、繁體中文和 English。内置字体使用 HarmonyOS Sans 显示汉字，使用 Google Sans 显示拉丁字母和数字。可以切换到系统字体。剧名、题材和简介按片方提供的原文显示。

## 安装

从发行页获取适用的平台安装包。正式发行附件包含 SHA-256 校验文件，Android APK 使用发布证书签名。[发行版本](https://github.com/blueokanna/Sableen/releases)

| 平台 | 发行物 | 本地构建或验证目标 |
| --- | --- | --- |
| Windows x64 | Inno Setup 安装程序 | 安装、资源核验和应用启动 |
| Android 7.0 及以上 | 通用 APK | ARM64、ARMv7、x86-64，支持 ADB 安装 |
| Ubuntu 24.04 x64 | DEB | 在干净的 Ubuntu 环境中安装并启动 |
| macOS（Apple 芯片与 Intel） | 经公证的通用应用 ZIP | 解压后将应用移到「应用程序」文件夹 |
| Web | ZIP | Flutter 前端、Rust Wasm 和离线应用外壳 |
| iOS | 手动启用 CI 构建 | 模拟器测试和无签名构建 |

本地构建使用 Flutter `3.50.2`、Dart `3.14.2` 和 Rust `1.99.1`。Windows 需要 Visual Studio C++ 桌面开发工具、x64 Visual C++ 运行库及 Inno Setup 6。Android 需要 JDK 17、项目指定的 Android SDK 和 NDK，以及用于部署的 Platform Tools。[本地构建](docs/development.md#本地构建) · [依赖配置](.github/actions/setup/action.yml)

## 媒体与数据

原生客户端优先使用官网发布的完整分集表。官网缺少完整数字标识时，客户端通过现有访客会话请求 App 详情。剧集身份、声明集数、分集 ID 和集序通过校验后才写入缓存，长整数 ID 全程以字符串传递。App 详情响应体为空时，同一会话重试一次。刷新失败时仍可使用此前缓存的分集或内置片源。[红果按需播放](docs/development.md#红果-app-按需播放)

按需取址遇到空响应、限流或匿名会话拒绝时，客户端以 30 秒为最小间隔自动更换匿名访客设备并重试当前分集，单次取址最多轮换一次；轮换或重试仍失败时，才使用同集已核验的公开预览并保留正片进度。原生播放器支持片方 HLS、已核验媒体文件及片方 Clear Key 许可端点。加密 MP4 的解密与容器重写在本地代理内完成，临时密钥保存在内存中，切集或退出后撤销播放会话。准备加密片源时若主地址暂时不可用，可尝试同档备用地址。[片方授权播放](docs/development.md#原生-cenc)

Web 在线播放由 Sableen 的 Service Worker 管理，媒体请求不携带凭据，使用 `no-store`。正片支持按字节范围读取。接播时可从预缓冲片头的末尾继续加载，往返切集复用同一个视频元素。红果公开预览可由浏览器直接播放。显式下载的副本保存于站点 Cache Storage，再通过本地 Blob 播放。清除站点数据会移除副本。已下载的原生加密媒体仍需联网取得临时许可证。[Web 部署](docs/development.md#web-部署)

## 开发与发布

CI 检查 Rust 和 Flutter、播放样片、平台构建和安装结果。发布前核对安装包摘要并生成构建来源证明。仓库配置片方清单或启用完整片源审计后，还会逐集核验正片覆盖。[构建与媒体验收](docs/development.md) · [工作流](.github/workflows/stable.yml)

## 许可与第三方内容

Sableen 是独立项目，与红果短剧及其运营主体无隶属、合作或背书关系。仓库许可证适用于项目代码。第三方内容和商标的权利归相应权利人所有，内容与服务的使用受适用法律、平台条款及授权范围约束。项目按许可证所列条件提供。[项目许可证](LICENSE) · [问题与权利反馈](https://github.com/blueokanna/Sableen/issues)
