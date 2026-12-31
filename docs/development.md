# 本地构建、媒体接入与发布

[English](development.en.md) · [项目主页](../README.md)

## 本地构建

CI 固定 Flutter `3.50.2`、Dart `3.14.2`、Rust `1.99.1` 和 flutter_rust_bridge `2.13.0`。版本检查、验包和发布由 `sableen-ci` 执行。现有片源维护脚本及其测试使用 Python 3.11 或更高版本。在仓库根目录按锁文件恢复 Flutter 和 Cargokit 依赖。Flutter、Rust crate、FFI 插件和 Apple Pod 的发行版本由 CI 核对，应用构建号以 `pubspec.yaml` 为准。[工具链配置](../.github/actions/setup/action.yml)

`sableen-ci` 用 NextJSON 读取 Flutter 的 YAML 配置、Cargo 的 TOML 清单和鸿蒙的 JSON5 配置，也用它处理资产清单、命令输出和发布流程中的 JSON。

```sh
flutter pub get --enforce-lockfile
dart pub get --directory rust_builder/cargokit/build_tool --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub test
cargo +1.99.1 fmt --all --check --manifest-path rust/Cargo.toml
cargo +1.99.1 clippy --locked --manifest-path rust/Cargo.toml --workspace --features web-server --all-targets -- -D warnings
cargo +1.99.1 test --locked --manifest-path rust/Cargo.toml --workspace --features web-server
cargo +1.99.1 test --locked --manifest-path tool/ci-rs/Cargo.toml --all-features
python -m unittest discover -s tool/ci -p 'test_*.py'
```

### 应用内更新

启动完成后，客户端异步查询 [GitHub 最新正式版](https://api.github.com/repos/HyperionAura/Sableen/releases/latest)。同一进程每六小时最多自动检查一次，手动检查可随时重试。检查失败时保留上次结果，不中断播放。版本取自 Flutter 编译时提供的 `FLUTTER_BUILD_NAME` 和 `FLUTTER_BUILD_NUMBER`。比较时逐段按数值排序，`1.0.7+10` 高于 `1.0.7+9`。

客户端只接受当前平台对应的固定文件名、仓库路径和 GitHub 提供的 `sha256:` 摘要。下载写入应用缓存中的独立目录，取消或校验失败时清除临时文件。打开安装包前再次校验。摘要能发现文件损坏，发布者身份仍依赖 GitHub 仓库和各平台签名。可用以下命令测试真实的 Windows 附件下载和校验，测试结束后清理文件，不运行安装程序。命令行测试使用 `HTTPS_PROXY` 等环境变量，应用使用系统代理。

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_GITHUB=true test/update_test.dart
```

- Android 核对包名、目标版本码和签名证书。系统要求授权时，在设置中允许此来源安装应用，返回后再次点「安装更新」。本地调试签名与正式签名无法互相覆盖。卸载会删除应用数据。
- Windows 和 Ubuntu 将校验后的 EXE、DEB 交给系统。macOS 在访达中显示公证 ZIP，用户解压并替换应用。iOS 当前只提供发行信息。
- Web 的「更新并刷新」检查本站 `version.json`。部署新版本时同步替换全部文件，并让浏览器重新验证入口、脚本和版本文件。若离线外壳已启用，页面会等待新 Service Worker 完成资源校验并激活。

### HarmonyOS

`ohos` 是面向手机和平板的 Stage 工程。ArkWeb 从 HAP 内部读取 Flutter 前端、Rust Wasm、字体和目录，不依赖远端站点托管。播放依赖 ArkWeb 的 WebAssembly、Service Worker 和媒体解码能力。原生端专用的按需片源、NFC 和扫码没有接入此工程。

安装 DevEco Studio、HarmonyOS SDK `26.0.1`、Python 3.11 以上版本、`flutter_rust_bridge_codegen 2.13.0`、`wasm-pack 0.15.1` 和 Rust `nightly-2026-11-08`（含 `rust-src`）。从仓库根目录运行下列命令。构建期间请勿在同一目录运行其他 Flutter 构建。

```powershell
python tool/build_harmony.py --studio 'D:\DevEco Studio'
```

脚本核对 `pubspec.yaml`、Flutter 产物与 `ohos/AppScope/app.json5` 的版本，执行 Hvigor，再校验 HAP 的包名、构建模式、版本和每个内置 Web 文件。构建号按与 Android 相同的规则编码。仅修改 ArkTS 时可加 `--reuse-web`。真机调试和上架需要在 DevEco Studio 中配置匹配 `com.blue.sableen` 的签名。请勿提交密钥和本机签名配置。

开发模拟器允许安装未签名 HAP。启动并解锁模拟器后，运行以下命令。若连接了多台设备，在 `install` 和 `shell` 前加上 `-t` 和目标设备标识。

```powershell
$hdc = 'D:\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc list targets -v
& $hdc install -r 'ohos/entry/build/default/outputs/default/entry-default-unsigned.hap'
& $hdc shell aa start -a EntryAbility -b com.blue.sableen
```

鸿蒙端可查看 GitHub 发行信息，「检查应用市场」通过 AppGallery Kit 检查当前应用是否有可用版本，并调用系统升级弹窗。GitHub 发布与应用市场上架是两条独立流程。当前 `main` 的公开发布流程不分发未签名 HAP。

在 HarmonyOS `7.0.0.130` 手机模拟器（720 × 1440）上，`1.0.7+2` 已完成未签名 HAP 安装、冷启动、公开视频播放、[返回剧场](screenshots/harmonyos-theater.webp)、GitHub 版本检查、许可页和外部浏览器跳转。AppGallery Kit 返回 `resultCode=-1`，应用显示检查失败提示。尚未验证真机安装或应用市场升级。

### Windows x64

安装 Visual Studio 的「使用 C++ 的桌面开发」工作负载与 Inno Setup 6。项目打包脚本从 `build/windows/x64/runner/Release` 收录应用和运行资源。从仓库根目录执行构建，并将 `APP_VERSION` 设置为应用版本、`SABLEEN_VC_REDIST` 设置为含 `vcruntime140_1.dll` 的 x64 Visual C++ CRT 目录。使用 Inno Setup 编译器编译 `tool/ci/windows.iss`，默认产物为 `dist/Sableen-windows-x64-setup.exe`。可通过编译器的输出目录选项指定其他路径。[安装包定义](../tool/ci/windows.iss) · [运行库定位与安装验证](../.github/workflows/stable.yml)

```powershell
flutter build windows --release --no-pub
```

同一工作目录中的 Windows 调试构建和发行构建共用 `windows/flutter/ephemeral`。请按顺序运行调试集成测试和发行构建。打包时可将 `Release/flutter_windows.dll` 的 SHA-256 与当前 Flutter SDK 下的 `bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll` 对照。

`media_kit` 1.2.6 调试版为 Dart 热重启保存原生指针，临时文件名只含进程号。为避免 Windows 复用进程号后读取失效指针，调试版在进程启动和正常退出时清理当前进程号对应的文件。同一进程内的热重启仍可复用该记录。[Windows 启动代码](../windows/runner/main.cpp)

### Android

准备 JDK 17、Android SDK Platform 36、CMake 3.22.1、项目指定的 NDK 和 Platform Tools。以下命令生成包含 ARM64、ARMv7 和 x86-64 的通用 APK，并将其覆盖安装到 ADB 已授权的设备上。覆盖安装要求设备上现有应用与 APK 使用相同证书。连接多台设备时，通过 ADB 的 `-s` 选择目标设备。构建时若未配置 `android/key.properties`，Gradle 使用本机调试证书签署 Release 模式 APK。[签名配置](../android/app/build.gradle.kts)

```sh
flutter build apk --release
cargo +1.99.1 run --locked --manifest-path tool/ci-rs/Cargo.toml -- verify-assets build/app/outputs/flutter-apk/app-release.apk
adb devices -l
adb install -r build/app/outputs/flutter-apk/app-release.apk
adb shell am start -W -n com.blue.sableen/.MainActivity
```

仅构建 ARM64 时，运行 `flutter build apk --release --target-platform android-arm64`，默认输出为 `build/app/outputs/flutter-apk/app-release.apk`。指定单个目标架构时，Gradle 同步过滤播放器等原生依赖，避免 APK 声明缺少 Flutter 和 Rust 库的架构。从 `1.0.6+1` 起，Android 以发行版本和构建号生成 `versionCode`（例如 `1.0.6+1` 对应 `1000601`，`1.0.7+1` 对应 `1000701`）。可覆盖使用同一证书的旧版。使用 `--split-per-abi` 时，Flutter 会按架构添加偏移。`verify-assets` 检查 APK 时要求通用包包含上述三种架构。

`sableen-ci android-catalog` 在应用冷启动后核对「猜你喜欢」及两个红果频道的选中状态和可见剧目。通过片方正片审计后，CI 在独立模拟器上运行 `android-offline`，按剧名定位作品并下载指定分集。模拟器断网后，测试冷启动应用，从「下载」页打开同一集，在回放前后确认系统均无默认网络。

Android CI 先编译测试 APK 和通用发行 APK，再启动模拟器。Ubuntu 显式安装 `libpulse0`，并在启动前用 `ldd` 检查 QEMU。第 61 次运行的两份启动日志均记录了缺少 `libpulse.so.0`，进程在系统开机前退出。首选 API 35 Google APIs、KVM 和 Xvfb/Mesa，备用使用新建的 API 34 AOSP 虚拟设备、独立 ADB 端口及无窗口 SwiftShader。备用只处理显示初始化、开机和已识别的测试连接故障。测试断言失败会直接使作业失败。两次尝试分别上传模拟器日志和可用的测试诊断。[工作流](../.github/workflows/stable.yml) · [验收脚本](../tool/ci/android-smoke.sh)

Android 在后台校验 FlickReels 下载文件的 SHA-256 时，同步记录 MPEG-TS 的视频随机访问点和时间戳。打开已校验的分集时，应用生成仅引用同目录 `.ts` 文件的本地 HLS 字节范围清单。续播或拖动时间轴时，解码器可从目标位置之前的关键帧开始读取。原文件无需转码或复制，删除下载时一并清理清单。[下载队列](../lib/download_queue.dart) · [本地 HLS 索引](../lib/offline_hls.dart)

《少夫人来自东北3》和《十八岁太奶奶驾到，重整家族荣耀第五部》首集的本地清单分别为 2,179 和 1,941 字节。两集通过清单读取的音视频流摘要、包大小和时间戳与原文件一致。使用 FFmpeg `-copyts` 保留源时间戳后，每集在 11 个位置定位，包含 42 ms、5.282 秒和 10 秒分段边界前后。每个位置的连续 3 帧均与顺序解码的对应画面匹配，比较前统一缩放至 96×168。

测试将在线和离线播放画面与片方参考帧比对。对于 FlickReels HLS，先按播放顺序拼接分段，核对总字节数和 SHA-256，再提取参考帧。离线回放还会暂停、拖回片头并恢复播放，再次比对两帧不同的画面。[Android 验收流程](../tool/ci/android-smoke.sh) · [离线回放检查](../tool/ci-rs/src/android/media.rs)

Android 17 x86-64 模拟器上的通用 APK（SHA-256 前 16 位 `6f591c6ca2cbbc32`）通过《少夫人来自东北3》首集断网冷启动回放。暂停并跳至 1:29 后的两张截图分别匹配原片 89.0 秒和 95.0 秒的画面。退出并再次断网冷启动后，截图匹配 101.6 秒和 113.6 秒的画面。两次拖回片头均能继续播放，退出播放器 7 秒后均已释放解码器。

单独核验短剧频道时，在独立模拟器上启动全新安装的应用，确保 `adb`、`curl`、`ffmpeg` 和 `ffprobe` 位于 `PATH` 中，然后运行 `cargo run --locked --manifest-path tool/ci-rs/Cargo.toml --features android-offline -- android-offline hongguo`。将 `hongguo` 换成 `comic` 可核验漫剧频道，省略频道名则核验两个频道。各频道剧单的第一部作品须有可下载且已核验的正片。测试会临时关闭模拟器的 Wi-Fi 和移动数据。

## 首页推荐

「猜你喜欢」、红果频道和启动推荐复用本机收藏和最近 512 条分集记录。观看信号结合实际观看时长、观看比例，以及 4 天和 35 天两档半衰期。同一系列的观看贡献按对数累积。推荐首集已正常解码、实际观看约 0.3–4.5 秒后明确上滑，才记录一次短期跳过。同题材有多个不同系列被跳过时，小幅下调该题材的推荐权重。跳过记录独立保留最多 128 条，14 天后停止参与推荐。

「猜你喜欢」默认按 **80% 漫剧、20% 短剧** 选片。同一系列保留片源优先级最高、同级得分最好的那一季。每个片源优先级内按「漫、漫、短、漫、漫」排满整组。无法凑齐一组时，展示该级已有候选。Web 先排有可用文件的条目。两个独立频道仍展示全部季度，搜索、收藏、启动首播和季末接播各自独立。

每日排序使用本地日期作为随机种子。Dart 直接查热榜名次，每个候选只算一次兴趣分。没有正向信号时跳过词频统计，有信号时只统计命中的题材与剧名二元组。每个位置从对应队列前 32 项中选择，按最近四项的题材交并比和剧名相似度降低重复。滑动窗口只补算新出现的比较项。返回剧场保留顺序与滚动位置，跨日或手动刷新时重排。[推荐排序](../lib/recommendation_rank.dart) · [兴趣权重](../lib/viewing_interests.dart)

设候选数为 `n`。在剧名与标签长度有界时，打分后的排序和重排合计耗时 `O(n log n)`，辅助空间 `O(n)`。没有构造两两相似度矩阵。Windows 原生集成测试以空历史加载内置目录，首次排序和九次手动刷新均选出 16 部漫剧与 4 部短剧。测试逐组断言比例，并检查剧目 ID 唯一。

正片结束后先查同季下一集，季末再查下一季的首集。内置目录提供系列编号，在线条目使用规范化后的完整剧名和季序匹配。原生端可在季末按完整剧名补查和加载分集。重开已看完的季末记录也会检查下一季。系列结束后按题材和剧名相似度在靠前候选中抽取，相关作品都看过后从较早看过的作品继续。同一系列内有缺集时保留选集入口。[季度匹配](../lib/season_identity.dart) · [相关作品选择](../lib/related_titles.dart)

网络连续 16 秒无进展或解码连续 8 秒停滞时触发恢复。即使缓冲仍在增长，播放位置连续 30 秒不动也会触发恢复。原生端仅在进度停住时检查 mpv，连续两次处于空闲状态可提前恢复。临时打开失败、异常中断和停滞共用两次重试，分别延迟 1 秒和 2 秒，保留集数、进度和倍速。取址冷却单独允许一次自动重试。连续播放 20 秒后重置两项额度。退出、暂停、切集或进入后台会取消待执行的重试。[播放恢复](../lib/playback.dart) · [停滞判定](../lib/playback_stall.dart)

原生端直接打开红果官网 MP4 失败后，可对同一地址查询当前文件大小，改用校验字节范围的本机会话。预取会话播放失败时释放该会话并尝试直连。Android 在仅有声音或第二次恢复时，可临时使用本集提供的下一档较低清晰度，不修改后续分集偏好。[原生打开](../lib/player_open_native.dart) · [清晰度选择](../lib/playback_source.dart)

Windows 上可用以下命令复测《纨绔世子，我的目标是娶公主》。测试将两季最后一集分别定位到片尾前 3 秒，等待实际完成事件，检查第二季首集、后续推荐作品的解码输出和播放倍速。运行时需要在线索引和片源可用。

```powershell
flutter test -d windows --dart-define=SABLEEN_VERIFY_LIVE_SEASONS=true '--name=Live Hongguo index resolves consecutive seasons' integration_test/playback_test.dart
```

## 启动推荐与跨设备续看

冷启动先显示播放准备画面。有效的接力链接优先打开指定分集和时间点。首播和「播放推荐」对每个系列的发行首集重新加权抽样。已核验正片与红果官网视频优先，正片有额外权重。实际观看、收藏、题材匹配和热度影响抽中概率，近期曝光降低权重。存在同组候选时，连续两次首播避开同一系列。[启动推荐](../lib/startup_recommendations.dart)

「设置 → 存储 → 清理缓存」会清除可重建的榜单、分集和图片缓存。应用从上次清理起计算 7 天，在启动、回到前台和持续运行时检查。收藏和观看记录分别保存所需的剧目元数据，清理后仍能显示剧名。已下载的文件由下载管理独立维护。[缓存清理](../lib/library.dart)

片源准备期间和正片前 10 秒，可上滑或点「换一部」播放另一部作品的首集。同一轮推荐会合并同系列，划到末尾后继续使用常规分集导航。停留观看时按发行顺序接播。浏览器首播默认静音，有声起播被浏览器拦截时也会继续静音播放，可在播放器开启声音。仅提供公开片段的条目按片段播放。

点播放器的分享图标打开「接力续看」。发送端可以展示二维码或复制链接，接收端可以切换到「接收」，也可以从剧场打开接力入口。链接支持手动输入和粘贴。二维码和链接使用同一份版本化记录，包含作品版本、分集、位置和片长。接收端校验记录，并在本机解析对应片源。片源或版本不可用时保留当前播放。

| 平台 | 扫码与 NFC |
| --- | --- |
| Android | 可扫码。开启 NFC 的设备可接收，具备 HCE 的设备可发送。发送端打开「NFC 碰一碰」，接收端选择「NFC 接收」，再将两台设备的背面靠近。 |
| iOS | 可扫码，也可通过 Core NFC 接收 Android 发来的进度。iPhone 作为发送端时使用二维码或链接。签名描述文件需包含 Runner 的 TAG 读卡权限。 |
| macOS 和 Web | 有相机且授予权限时可扫码。Web 扫码需要 HTTPS 或本机回环地址，也可直接打开 Web 端生成的续看链接。 |
| Windows 和 Linux | 可展示二维码，接收端可粘贴续看链接。 |

NFC 仅在发送界面开启且应用处于前台时提供数据。测试碰一碰时，至少使用一台支持 HCE 的 Android 真机，按 Android → Android、Android → iPhone 分别核对分集和时间轴。二维码可用两台设备按相同步骤对照，然后检查受限版本的处理。[续看记录](../lib/playback_handoff.dart) · [Android NFC 通道](../android/app/src/main/kotlin/com/blue/sableen/NfcHandoffChannel.kt) · [iOS Core NFC](../ios/Runner/HandoffNFC.swift)

以下集成测试使用发行方的公开正片，检查续看集数与时间轴、启动上滑换剧和播完接下一集。原生 HLS 在播放进度开始推进后定位到接力时间点，确保播放器已能执行定位。[集成测试](../integration_test/playback_test.dart)

```powershell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_PUBLISHER_STREAM=true --name 'A playback handoff opens|Startup recommendations swipe' integration_test/playback_test.dart
```

## 搜索与播放布局

底部胶囊栏进入收藏，剧场页头打开下载，单列与双列留在设置。重复点击剧场先回到顶部，到顶再次点击或下拉会共用同一刷新请求。导航高亮以弹簧滑动，刷新指示器使用 Material 3 形状变换。静态背景和视频纹理与动效分层绘制。开启减少动态效果时，形变停止，导航立即就位。

长按、右击卡片或在卡片获得焦点后按 Shift+Enter，可以查看简介和标签。内置简介来自片方详情页，并按剧目 ID 校验。使用 `python tool/refresh_catalogs.py --synopses` 更新。在线剧目优先复用已知资料，缺失时按 ID 合并查询。[简介面板](../lib/drama_details.dart) · [片方资料](../assets/publishers/hongguo-synopses.json)

搜索优先显示本机匹配项。排序综合标题前缀、连续关键字、词序、题材和简介，并以字符二元组相似度识别轻微错字。输入停顿 260 ms 后，原生客户端用与播放相同的匿名安装请求红果 App 关键词接口；该请求复用 7.2.2.32 签名、只接受 branch-0 摘要，并按搜索游标合并最多 3 页。App 接口失败或返回空页时才使用网页索引，网页接口再失败则保留本机结果；若 App 已成功返回空结果，不再显示网络错误。搜索与榜单共用剧目目录、分集查询和播放入口。[排序实现](../lib/search.dart) · [App 搜索](../rust/src/hongguo/search.rs) · [网页回退](../rust/src/api/discovery.rs)

相同搜索词、同一剧目的分集或演职员查询分别合并在途请求。搜索结果按 ID 缓存 60 秒，最多 20 个词，榜单刷新时清空。仅由搜索引入的剧目通常保留最近 384 条，当前响应、榜单、收藏、观看历史和已加载的分集单独保留。榜单在冷启动、剧场到顶后二次点击或下拉时刷新。常规切换标签和从播放器返回保留当前推荐。封面使用公开 HTTPS 地址，受信任图床的 `novel-pic` 对象转换为 640 像素宽的 JPEG 变体。

原生搜索、App 分集查询和播放共用一份访客安装资料。并发首次请求等待同一次注册。客户端在发出业务请求前尝试保存资料，磁盘写入失败时可在当前进程内继续复用。搜索或取址超时后，已启动的注册仍可完成并供后续请求复用。重置会阻止旧注册写回，损坏的资料会在下一次初始化时修复。系统代理只合并相同 URI 的并发解析。固定 API 域名按代理和响应大小限制复用最多 4 个客户端，复用期为 30 秒，每个客户端每主机最多保留 3 条空闲 HTTP/1.1 连接。带凭据的代理不进入缓存。[访客会话](../lib/hongguo_session.dart) · [网络配置](../rust/src/http.rs)

支持原生分集查询的剧目在首次打开前显示「打开加载分集」。加载反馈留在原卡，响应到达后更新片源覆盖。卡片和选集均显示正片、按需播放和公开预览的状态。

`TheaterMotion` 集中定义 Material 3 Expressive 弹簧、面板过渡和海报航迹。按钮、图标按钮和链接按钮启用 Expressive 形态与状态过渡；切回剧场标签时使用强调减速曲线回到顶部。顶部、底部控件和遮罩共用一个动画时钟，切集弹簧继承抬手时的位移和速度。系统开启减少动态效果时，控件和面板直接切换，滑动仍可切集，等待加载时显示静态状态图标。Flutter 的 Hero 图层处理海报过渡，视频纹理持续挂载。[动效参数](../lib/theater_motion.dart) · [切集手势](../lib/episode_swipe.dart)

9:16 短剧按可用宽高等比居中显示，宽屏上的控件靠近画面边缘。点按画面中段的左侧或右侧可快退或快进 5 秒。点正中或按空格播放、暂停。左右方向键每次跳转 5 秒，连续按键会合并待执行的定位。上下方向键按集序切换，开场的上滑手势仍可换剧。[键盘与点击](../lib/playback_shortcuts.dart)

点按画面上方、下方或按 `C` 显示、隐藏控件。播放时控件闲置 3 秒后收起，缓冲和播放器状态通知不会重新开始计时。暂停、拖动时间轴和打开面板时保留控件，更多菜单与辅助功能操作都提供主动隐藏入口。自动接播保持底栏收起。面板打开期间遇到片尾时，关闭面板后继续接播。[播放状态](../lib/playback.dart) · [播放器控件](../lib/playback_chrome.dart)

Android 真机播放红果按需视频时，优先使用 `mediacodec` 硬解和 `mediacodec_embed` 直接输出。切换清晰度时，播放器在打开新片源前按所选档位调整视频表面尺寸，再从原进度开始解码，避免首帧触发表面重建并重置进度。若起播后只有声音、无法取得画面尺寸，恢复流程可在原有重试额度内切换到通用 GPU 输出。[视频表面](../lib/playback_window.dart) · [片源切换](../lib/playback.dart)

`media_kit_video` 2.0.1 在 Android 调整视频尺寸时会替换 `Surface` 的 JNI 全局引用，清理时又按数值去重。Android 可重新分配已释放的引用编号。Gradle 在编译副本中延迟释放被替换的引用、移除复用编号的旧记录并在清理时将当前编号清零。Windows 在注销 Flutter 纹理并清理 mpv 渲染上下文后才响应 `Dispose`，并让尺寸切换与光栅线程读取使用同一把锁。Direct3D 设备丢失后进入清理路径，无活动纹理时直接在渲染线程清理。两个构建均在临时副本上应用修复。升级插件后复测暂停切档、反复打开播放器和退出窗口。[Gradle](../android/build.gradle.kts) · [Windows 释放修复](https://github.com/media-kit/media-kit/pull/1474) · [Windows 纹理修复](https://github.com/media-kit/media-kit/pull/1468)

Android 12 及以上根据帧率与倍速的乘积请求同分辨率的无缝显示模式，候选刷新率至少为 60 Hz。暂停或离开前台时撤销请求。最终模式由 Android 决定。[Android 显示模式](../android/app/src/main/kotlin/com/blue/sableen/MainActivity.kt)

紧凑竖屏把剧名、选集和时间轴放在底部安全区。右侧操作的触控区域为 48 dp，间距 12 dp，可用高度不足时并入底栏。横屏入口跟随画面下缘。主动切换横屏时优先等待系统窗口旋转，系统锁定方向时在播放器内旋转。横向可用宽度至少 840 dp 且高度至少 480 dp 时，选集使用侧面板。系统报告铰链或半开折痕时，视频和面板落在同一块连续显示区域。[视口](../lib/playback_window.dart) · [面板](../lib/player_sheet.dart)

手机端设置的「权限与功能」可打开系统应用权限页。支持画中画的 Android 设备还可单独控制播放器是否显示小窗入口，并在同一页查看和管理系统授权。系统授权状态在返回应用后刷新。[权限设置](../lib/device_access_settings.dart)

常规切集与切档复用播放器和视频组件。libmpv 关闭磁盘缓存。移动端在片长和字节数已知时，按平均码率估算 24 秒前向缓冲，再留 50% 峰值余量，向上取整到整 MiB，限制在 3–8 MiB。缺少数据或自动恢复时使用 8 MiB，回看缓存为 0.5 MiB。桌面端前向和回看缓存分别为 16 MiB 和 2 MiB。以上是解复用缓存上限，进程 PSS 还包括解码帧、纹理和系统资源。[播放缓存](../lib/player_open.dart)

内置红果目录复用发行 ID 列表。正片和预览按位置存放，其他分集按需生成，每季最多复用 8 个临时分集对象。Windows 实测加载的 8,400 个分集位置中，50 个带有目录文件元数据。按发行顺序排列的列表相邻切集只需 `O(1)` 查询。发生缺集或顺序不一致时按 ID 核对，避免跳过缺口。续播查找只索引匹配的历史记录，最坏从逐条遍历整季降为 `O(历史条数 + 分集数)`。[分集索引](../lib/episode_media.dart)

Flutter 图片缓存上限为移动端 24 项、6 MiB，桌面端 64 项、16 MiB。海报解码按显示宽度和最高 2.5 倍像素密度估算。内存紧张时停止预取，清除闲置图片、演职员、搜索和分季缓存，保留当前播放、收藏与进度。弹幕最多复用 64 份文字排版，播放时间插值窗口最长 400 ms。暂停、缓冲和减少动态效果模式下停止滚动。[弹幕排版](../lib/danmaku.dart)

在线正片的[预缓冲队列](../lib/playback_prefetch.dart)按实际接播顺序保留至多三集，依次考虑同季、下一季和相关作品。当前进度达到 50% 时，三集的片头目标分别为各自时长的 30%、20%、10%，达到 80% 时增至 50%、40%、30%。队列可在读取一批媒体数据时解析下一片源。每批完成后重新检查进度，优先补齐最近一集缺少的部分。切集时播放器接管已准备的会话，后续条目按新顺序复用。若片源仍在解析，最多等待 2 秒再按常规流程打开。

推荐开场播放满 700 ms、常规播放满 1 秒后，有约 5 秒的当前集缓冲余量就预热最近的下一部或下一集。余量约有 8 秒时扩至后三个位置。发生卡顿后，接下来 15 秒以 9 秒和 12 秒作为两档余量。换集后复用窗口内的会话，合适的现播会话可留给回划，移出窗口时释放。片头按块预取，原生 MP4 首批为 256 KiB，HLS 首段最多 4 MiB，源查询和索引另计。官网 MP4 在准备时查询当前文件大小，切换时可直接复用会话。手动滑动对未完成的片源查询最多等待 180 ms。[原生预取](../lib/playback_prefetch_native.dart)

滑动时显示目标剧名或集数，松手时核对作品和分集 ID，避免推荐窗口结束后误切。首次取址、连续切集或自动重试时，新的选择会中止对上一次取址的等待。整部作品播完后，一旦选定下一部作品，即可在首集加载时继续切集。迟到的会话会被释放，未播放的分集不会写入观看历史。切集时优先显示已有海报，加载提示延迟 200 ms 显示。续播时先显示已知进度，取得总时长后再启用时间轴并显示缓冲范围。[播放反馈](../lib/playback_feedback.dart)

点击剧目时优先使用已有分集。剧单收录的红果官网 MP4 可直接打开，时间轴以解码得到的实际时长为准。明显短于发行时长的官网视频显示为预览。续看只复用时长相符的记录，预览不会覆盖已有正片进度。需要查询分集时，播放页显示进度并支持返回。网络连续 16 秒无进展、解码连续 8 秒停滞时尝试恢复，临时故障最多从原进度重开两次。[播放器](../lib/playback.dart) · [停滞检测](../lib/playback_stall.dart)

原生播放器拿到首帧即起播，数据耗尽后等待约 2 秒可播放数据再恢复。预缓冲不创建额外解码器。当前集已缓冲至片尾，或按当前倍速至少还能播放 5 秒时，才申请下一批预取。暂停、拖动和缓冲会暂停新块请求。待用会话 5 分钟后过期，退到后台、切换清晰度、退出或发生内存压力时回收。

[MP4 时间索引](../rust/media-core/src/mp4.rs)根据音视频采样时间和文件偏移计算所需范围。原生端按 256 KiB 块写入匿名临时文件，加密内容保持密文。片方 HLS 按 `EXTINF` 累加至完整分段，播放时从本机读取已缓存分段，其余按需请求。原生端每集临时数据上限为 64 MiB。Web 对允许跨域读取 Range 的 MP4 使用每集最多 32 MiB 的 Blob，交由当前页面的 Service Worker 接续读取。未命中或准备失败时走常规播放流程。[原生实现](../lib/playback_prefetch_native.dart) · [Web 实现](../lib/playback_prefetch_web.dart)

原生远程 MP4 和 CENC 播放按 256 KiB 对齐。每个媒体会话的前台读取和预取共用 8 个 Range 请求通道。单块请求直接读取，长请求按文件偏移顺序输出，首块就绪即可交付。每路交出一块才开始下一块，播放器读取变慢时会限制后续下载。开场预热先取一块，后续每批最多取 8 块，按序写入临时文件。[原生分块实现](../rust/src/cenc/source.rs)

每个前台响应最多有 8 块在下载或等待交付，外加 1 块正在写入，合计最多 2.25 MiB 有效载荷。会话通常最多缓存 4 块，预取时最多 8 块，写入临时文件后即可释放。上述数字按媒体字节计算，进程还需要线程栈、传输缓冲、文件索引和解码器内存。

Rust 从 HTTP 客户端接管独占的完整块，在同一块内存上原位处理 CENC 并直接写入回环套接字。共享缓存中的密文需要私有可写副本。文件读取复用一块缓冲区。HTTP 收包、系统网络栈和播放器解码仍可能复制数据。运行 `cargo test --locked --manifest-path rust/Cargo.toml foreground_and_prefetch -- --nocapture`，本地测试源会等 8 个不同的 Range 到齐后才响应，测试同时检查未对齐的起点、跨轮次顺序和短尾块。

Windows x64 本地回环测试使用 Rust Debug 构建，独立启动测试进程 5 次。前台按序交付 2,097,142 字节，耗时中位数 9.97 ms，范围 8.78–40.65 ms。用 `GetProcessMemoryInfo` 读取的最高工作集为 15.75 MiB，包含本地源站、前台读取和预取测试。计时范围是 `Source::stream` 到最后一块校验完成。外网、真机解码和首帧耗时需单独测量。

快速切集时，已取消的同步操作可能仍在等待网络返回。每个播放器将仍在执行的预取取址和写入分别限制为两项，包含已取消且尚未返回的任务。前台打开剧集独立执行。关闭会话后禁止继续提交媒体块。HLS 本机服务校验回环主机、端口和随机会话路径，拒绝附加查询参数的请求。

取址缓存按响应缓冲区的实际分配容量计费，总量上限 2 MiB，单项上限 256 KiB。超出单项上限的有效响应仍可用于当前播放。命中时共享只读响应，最后一个引用释放时清零。官网剧目页保存分集索引，单集页完成全量校验后只保留当前集的映射。剧集列表淘汰时同步更新剧库和下载目录，保留内置版本及独立的旧版下载信息。

已建立的 MP4 会话遇到连接中断、HTTP 302、408、500、502、503、504 或响应体截断时，可在原地址重新请求同一范围。每个范围共用两次重试，间隔为 150 ms 和 450 ms，预计等待后距首次请求满 4 秒时不再安排下一次。同主机请求保留 `If-Match`，跨 CDN 跳转不向新主机发送该头；每次响应都重新校验范围、编码、长度和已有的强 ETag。首次探测、访问拒绝、`Retry-After`、版本变化和超长响应均不执行这组重试。[范围重试](../rust/src/http.rs) · [响应校验](../rust/src/cenc/source.rs)

原生端首次打开 FlickReels 正片时，播放器通过本机 `stream.m3u8` 复用已经校验的清单，按需转发分段，无需重复下载远端清单或创建临时目录。接管预取会话时使用 `index.m3u8`，可读取已保存的分段。移出缓冲窗口或退出时关闭回环端口和上游连接。自动重试时可重新解析并直接打开片方清单。

原生集成测试支持以下可选参数。`SABLEEN_VERIFY_PUBLIC_RANGES=true` 从短剧和漫剧目录各取一段公开预览，验证解码、暂停、拖动、播完、下载和本地回放。`SABLEEN_VERIFY_PUBLISHER_STREAM=true` 另测 FlickReels 公开正片、自动接播、接力和推荐。回放测试只允许解码器读取本地文件。

`SABLEEN_VERIFY_RANDOM_HONGGUO=true` 每次从红果短剧和漫剧各随机抽取三部，检查启动首播和剧目卡片的实际解码输出。官网返回正片时，样本须连续播放到第 12 秒。将 `DEVICE` 换成 `windows` 或 Android 设备 ID。

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO=true --name 'Random Hongguo' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_CHARTS=true` 从红果实时榜单的短剧、漫剧中各随机抽取一部未内置片源的作品，经过分集查询、官网取址和实际解码。每部均须确认官网视频达到正片时长，并播放到第 12 秒。

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_CHARTS=true --name 'Random Hongguo online chart premieres decode' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_PAGES=true` 从两个红果频道各随机抽取一部，随机核对第 2 或第 3 集的官网入口。日志分别记录页面是否匹配、是否有公开 MP4。入口匹配不计入播放成功次数。

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_PAGES=true --name 'Random Hongguo official episode pages' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_EPISODES=true` 每个频道随机选两部作品，每部随机选一集需通过红果 App 取址的非首集。测试要求视频输出已配置、缓冲已结束且播放位置达到 12 秒。未达到解码条件的样本在本频道抽测结束后汇总。日志记录剧名、集序、发布 ID、播放指标和错误类别，不输出播放地址或访客数据。

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_EPISODES=true --name 'Random Hongguo .* later episodes decode' integration_test/playback_test.dart
```

`attempts` 里的 `empty playback response` 表示本次取址收到空响应，`HTTP 429` 表示服务器明确限流。仅有剩余秒数表示请求在本机冷却期间就已停止。离线故障测试使用 `SABLEEN_CENC_TEST_FILE` 样片和回环 HTTP 服务，覆盖 HTTP 502、无响应、恢复后解码和重试次数耗尽。模拟取址冷却时，测试检查恢复期间没有失败面板或倒计时，切集后不再请求上一集。

`SABLEEN_VERIFY_FAST_HONGGUO_SWIPE=true` 从两个红果频道随机抽取真实片源，连续前划三次，再回划一次并前划返回，记录从手势到播放的时间和预取命中。测试触发 Flutter 内存压力通知，检查上一集会话释放后当前集是否继续播放，再验证退出时的回收。

在 Android 真机运行榜单首集、官网入口、后续集和快速滑动的组合回归，可使用 Profile 包。内置片库抽样排除 FlickReels 对应的剧目和发行版本。

```sh
flutter drive --profile --keep-app-running -d DEVICE --driver=test_driver/playback.dart --target=integration_test/playback_test.dart --dart-define=SABLEEN_HONGGUO_DEVICE_SUITE=true
```

`SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true` 按每部作品的发行顺序验证从首集起连续收录的公开正片。每集播放至少 3.2 秒后跳至片尾前 4 秒，由播放器自动接播。测试从上一集完成事件开始，每 80 ms 检查一次下一集的播放进度、时长、缓冲状态和视频输出，记录首次满足条件时的 `advanceMs`。每部作品复用同一个 `Player`，退出后核对每集的完成记录和清单端口。该测试会跳过剧集中段。

```sh
flutter drive --profile --driver=test_driver/playback.dart --target=integration_test/playback_test.dart -d DEVICE --dart-define=SABLEEN_VERIFY_PLAYBACK=false --dart-define=SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true
```

正式长剧验收同时设置 `SABLEEN_PUBLISHER_EDITION` 和 `SABLEEN_PUBLISHER_FULL_RUN=true`。所选版本须从第一集起连续收录至少 80 集，且与发行总集数相符。测试播放到每集自然结束，检查同一播放器接播、完成记录、至少 90% 的观看时长和端口关闭。将运行驱动的环境变量 `SABLEEN_PLAYBACK_TIMEOUT_MINUTES` 设为高于作品总时长的值。Android CI 使用本地 CENC 样片验证 101 集接播，通过播放器事件逐集记录播放进度和视频输出，并检查顺序、完成记录和资源回收。

`SABLEEN_CENC_EPISODES=101` 配合 `SABLEEN_CENC_TEST_FILE` 将仓库的一秒样片作为 101 个独立分集连续播放。若提供 `SABLEEN_CENC_SERIES`，连播测试改用该目录中的 `1.mp4` 至 `101.mp4`，每段 2 秒、720×1280。`SABLEEN_PORTRAIT_720` 和 `SABLEEN_PORTRAIT_360` 分别指向 25 秒的 720×1280 和 360×640 测试片。上述 CENC 样片使用仓库样片的测试 KID 和密钥。测试记录播放进度和视频输出均就绪时的耗时、解码器和进程 RSS，并检查快捷键、清晰度切换、续播和会话释放。样片可传设备文件路径或通过 ADB 反向转发的回环 HTTP 地址，计时前先保存至设备临时目录。样片连播只验证播放器行为，线上可播集数取决于片方提供的内容。

在项目根目录执行 `dart tool/ci/portrait_fixtures.dart`。该工具仅在开发机上用支持 libx264 和 AAC 的 FFmpeg 生成测试图案和音轨，每集使用不同色相和音调。可用 `SABLEEN_FFMPEG` 指定程序路径。在另一个终端中将 `DEVICE` 换成 `adb devices` 列出的真机序列号。测试结束后移除转发，并用 Ctrl+C 关闭样片服务。

```sh
adb -s DEVICE reverse tcp:37846 tcp:37846
flutter drive --profile --driver=test_driver/playback.dart --target=integration_test/playback_test.dart -d DEVICE --dart-define=SABLEEN_VERIFY_PLAYBACK=false --dart-define=SABLEEN_PORTRAIT_720=http://127.0.0.1:37846/portrait.mp4 --dart-define=SABLEEN_PORTRAIT_360=http://127.0.0.1:37846/portrait-low.mp4 --dart-define=SABLEEN_CENC_EPISODES=101 --dart-define=SABLEEN_CENC_SERIES=http://127.0.0.1:37846/series
adb -s DEVICE reverse --remove tcp:37846
```

启用 `SABLEEN_VERIFY_PREFETCH` 后，`Hongguo reuses` 集成测试检查片头预取、自动接播、手动上滑和内存压力下的会话回收。计时从上一集结束事件或手势松开开始，至目标会话有视频宽度、播放位置大于零且缓冲结束。测试每 80 ms 采样一次，结果包含采样延迟。

Windows x64 Debug 模式下播放《搭讪之王》时，两轮测试中复用预缓冲会话自动接播第 2 集分别用时 324 ms 和 524 ms，上滑到第 3 集分别用时 398 ms 和 494 ms，解码方式为 `d3d11va-copy`。上述数据仅适用于这两轮桌面端测试。

### Android 预缓冲测量

#### 1.0.7 ARM64 Release 实机回归

2026-12-26 在 PLK110（Android 17、ARM64）上覆盖安装 `1.0.7+1`，`versionCode` 为 `1000701`。本地 Release 开启 R8，使用调试证书签名。下列截图、连续滑动和连播观察来自调整解码器退出顺序前的构建。设备 `base.apk` 与该安装包的 SHA-256 均为 `5d29443b2793e334404d533e9633f1c07238aa0c3f623d46b8e6a8af80062817`。校验通过的项目包括签名、47 个资源、10 个 ARM64 原生库的 16 KiB 对齐，以及 Flutter 和 Rust 的可执行段。设备实际页大小为 4 KiB。

《诚信第一，我在都市找老赖们收债》第 26 集一度显示[还剩 2 秒自动重试](screenshots/android-retry.webp)。没有手动重试，随后恢复到 [540P，进度 0:19 / 2:09](screenshots/android-playback.webp)。[清晰度面板](screenshots/android-quality.webp)列出了五档。手动切至 720P 后进度达到 0:45，上滑至第 27 集、回划至第 26 集均保持 720×1280。返回剧场时「继续观看」显示 1:20，再次打开后以 540×960 推进至 1:25 和 1:33。尺寸取自该应用进程在 `dumpsys media.resource_manager` 中的解码器配置。

《和离后我带女儿横扫魔域》从[选集面板](screenshots/android-episodes.webp)打开第 32 集，画面从 0:01 推进到 0:09 和 [0:24 / 0:53](screenshots/android-comic-playback.webp)。三次解码尺寸均为 960×540。首次选集时已接播到第 33 集，那一轮截图不计入第 32 集的结果。

Release 按下方 Profile 日志中的剧目 ID、分集 ID 和实际片长重新打开同四集。截图从左到右依次对应表中四行。每集核对两次进度，分别为 0:06 → 0:22、0:09 → 0:25、0:05 → 0:21、0:09 → 0:24。这八个采样点的进程 PSS 为 249.2–254.0 MiB，每次均有一个 HEVC 硬件解码器。此处与 Profile 共用同一批样本。

![PLK110 上两部短剧与两部漫剧的 540P 后续集，分别为第 32、13、35、208 集](screenshots/android-540p-sample.webp)

#### 连续滑动与内存回收

同一进程从第 26 集开始，连续做五轮「上滑两次、下滑两次」。每轮结束等待约 6 秒再核对集号和进度。另用独立进程每 3 秒采一次样。[49 次采样的 CSV](measurements/plk110-1.0.7-stress.csv) 中，39 次有一个活动视频解码器，10 次没有，未采到两个同时活动的解码器。有解码器时进程 PSS 中位数为 249.8 MiB，最高采样 264.7 MiB。下表是按操作单独采集的读数，和等间隔采样的时点不同。

| 第 26 集检查点 | 播放位置 | 进程 PSS | 活动视频解码器 |
| --- | --- | ---: | ---: |
| 滑动前 | 0:10 | 250.0 MiB | 1 |
| 第 1–5 轮结束 | 0:21、0:32、0:42、0:52、1:01 | 249.9、247.7、248.6、248.2、250.6 MiB | 每次 1 个 |
| 发送内存压力通知前 | 1:13 | 251.5 MiB | 1 |
| 发送后约 10 秒 | 1:26 | 250.6 MiB | 1 |
| 返回剧场后 7 秒、22 秒 | 已退出 | 243.5、242.5 MiB | 两次均为 0 |

![20 次滑动前后每 3 秒采集的 PSS 和解码器数量。蓝线最高为 264.7 MiB，绿色方块代表一个活动视频解码器，灰色代表零个。](measurements/plk110-1.0.7-stress.svg)

压力通知通过 `adb -s DEVICE shell am send-trim-memory com.blue.sableen RUNNING_CRITICAL` 发送。该步骤只观测发送后是否还能播放。下方 Profile 测试单独检查 Flutter 收到回调后释放预取会话的行为。

#### 连播观察

冷启动打开《诚信第一，我在都市找老赖们收债》第 26 集，未拖动时间轴。截图记录到 0:07、0:23、0:46、1:11、1:36、1:59，随后第 27 集显示 0:39 和 1:00。该集此前已有观看进度。第 191 秒的截图全黑，随后出现另一部作品。切换原因无法从截图确认，本轮不计为同剧连续播放 5 分钟通过。[这轮的 64 次采样](measurements/plk110-1.0.7-5min.csv)每 5 秒记录一次，采样计时开始晚于播放器启动。前 34 次均为 540×960 HEVC，之后出现 640×360 AVC 和横向 HEVC。退出播放器 22 秒后该进程 PSS 为 223.1 MiB，活动视频解码器为零。

第二轮从剧场重新打开第 26 集。脚本仅轻点边缘显示控件，每次操作前核对前台应用和最近活动时间。5 分钟内未触发额外操作告警。11 张截图均显示同一部剧、540P 和变化中的画面。第 27、28 集沿用此前保存的进度，因此这轮覆盖三次自动接播，没有完整播放四集。

| 分集 | 启动后取样时间（秒） | 画面显示的播放位置 | 总时长 |
| --- | --- | --- | --- |
| 26 | 12、48、94、124 | 0:10、0:46、1:32、2:02 | 2:09 |
| 27 | 143、170 | 1:29、1:56 | 2:00 |
| 28 | 194 | 1:18 | 1:28 |
| 29 | 220、246、273、300 | 0:17、0:43、1:10、1:37 | 1:44 |

![同一部短剧依次接播第 26、27、28、29 集，四张截图均显示 540P](screenshots/android-continuation.webp)

播放期间另采集了 [45 个间隔 5 秒的样本](measurements/plk110-1.0.7-continuation.csv)，覆盖其中 220 秒。每次均有一个 540×960 HEVC 解码器，进程 PSS 为 237.4–249.2 MiB，中位数 242.6 MiB。返回剧场后 7 秒和 22 秒的 PSS 分别为 229.6、228.0 MiB，均无活动视频解码器。截图和抽样无法排除两次采样之间的短时卡顿。

#### 退出与重开

第二轮连播返回剧场时，Android 在 `BufferQueue has been abandoned` 后记录了 `MediaCodec UNKNOWN_ERROR`。当时播放器已开始退出。`mediacodec_embed` 模式下解码器直接写入 Flutter 的 Surface，mpv 接受停止命令时仍可能在卸载视频。后续构建在[释放播放器](../lib/player_open_native.dart)前先停止直出，检查 `idle-active`。若仍在卸载，分次等待总计最多 504 ms。停止或检查失败时仍执行释放。[退出顺序测试](../test/player_dispose_test.dart)

调整后重新构建并覆盖安装 `1.0.7+1`。PLK110 上的 `base.apk` 与本地 ARM64 Release 的 SHA-256 均为 `90f7116cc806c6dcbacaa673d798df46c7758f60cdc2bdc90e27790b5241d4f4`。对比两个 APK 的解压条目，只有 `lib/arm64-v8a/libapp.so` 内容发生变化。新包仍使用本地调试证书。

在同一进程内连续打开、播放并退出 6 次。前两次用接力链接从头打开故障样本第 26 集，进度分别从 0:11 推进至 0:25、从 0:10 推进至 0:26。其余四次按下方 Profile 抽样表的顺序重开，分别为 0:08 → 0:23、0:10 → 0:25、0:08 → 0:23、0:10 → 0:25。12 次播放采样均只有一个 HEVC 解码器，短边均为 540 像素。进程 PSS 为 237.9–243.7 MiB，中位数 240.6 MiB。[重开后的四集截图](screenshots/android-reopen.webp) · [19 个检查点的原始数据](measurements/plk110-1.0.7-reopen.csv)

每次返回剧场约 1 秒后采样，活动视频解码器均为零。六次进程 PSS 依次为 226.7、227.3、229.4、232.2、234.6、234.6 MiB。最后一次退出 7 秒后为 232.6 MiB，仍无活动视频解码器。此后检测到额外设备活动，脚本停止，未取得本轮的 22 秒读数。全程采集的应用日志未再出现上述队列和编解码错误，但每次退出仍有一条 `Codec2-LegacyGraphicBufferAllocator` 的 `deallocate()` 警告。首次与第六次退出的 PSS 相差约 8 MiB，需更长时间和更多轮次才能判断是否存在持续增长。

#### 复测方法

可在独立终端运行[内存采样工具](../tool/ci/android_memory.py)。先打开应用，再执行以下命令。采样期间切集，最后返回剧场并保持应用运行至少 22 秒。

```sh
python tool/ci/android_memory.py -s DEVICE --count 60 --interval 3
```

输出为制表符分隔的进程数据，时间相对首次采样，单位为秒。`pssKiB` 取 `TOTAL PSS`，`nativeKiB` 和 `graphicsKiB` 来自 `App Summary`，已计入总量。`count` 只统计当前进程仍注册的视频解码器。解码器配置与内存是先后读取的，切集瞬间可能跨越两种状态。工具遇到进程重启、系统输出格式不支持或缺少指标时会报错。PSS 受系统回收和共享页分摊影响，采样峰值不代表整个播放过程的最大值。

#### 1.0.7 默认 540P 真机抽测

2026-12-26，PLK110（Android 17、ARM64）运行 `SABLEEN_HONGGUO_DEVICE_SUITE` 的 Profile 构建。排除 FlickReels 后，每个频道随机选两部不同作品，再从各自的非首集中随机选一集。四次均只请求一次 540P。通过条件包括实际打开的会话属于目标分集、短边与返回的规格一致、`vo-configured=yes`、已结束缓冲且播放进度达到 12 秒。起播时间从挂载播放器前算到首次满足画面输出和进度条件。缓冲余量取采样时的缓冲终点减播放位置。

| 频道 | 抽中分集 | 解码尺寸 | 起播 | 播放位置 | 缓冲余量 |
| --- | --- | --- | ---: | ---: | ---: |
| 短剧 | 《散了，也安生了》第 32 集 | 540×960 | 2,010 ms | 12.066 s | 23.692 s |
| 短剧 | 《一把杀猪刀，供出女状元》第 13 集 | 540×960 | 595 ms | 12.100 s | 24.401 s |
| 漫剧 | 《伪人降临！我是全场唯一预言家第六季》第 35 集 | 960×540 | 836 ms | 12.033 s | 24.468 s |
| 漫剧 | 《烛九阴第九季》第 208 集 | 960×540 | 593 ms | 12.033 s | 24.468 s |

四集播放期间共采集 11 个 HEVC 样本，进程 PSS 为 235.5–253.6 MiB，每次只看到一个 `c2.qti.hevc.decoder`。本轮推荐首集连续切换时，进程 PSS 最高采样为 334.5 MiB。前进三次、回划一次再前进，回划和再次前进均复用了原会话。触发 Flutter 内存压力回调后，旧会话返回 404，当前会话仍可读，继续播放 3 秒未出现再次缓冲。卸载播放器后，轮询过的本机媒体地址均失效。系统日志出现了 `Codec2-LegacyGraphicBufferAllocator` 的 `deallocate()` 警告，尚未确定原因。这组短时数据不能说明长期内存趋势。

另测榜单首集《福运归途见真情》和《八零：悍夫娶个小福妻》，均推进至 12 秒。官网分集页《不熟又怎样》第 3 集和《一场酒席，映出全村人的心意》第 2 集通过身份核对，两页都没有公开独立 MP4。模拟取址空响应后，两次调用间隔为 5,006 ms，切集取消待执行的重试。这组模拟数据只验证计时器和取消行为。

#### 1.0.7 调整默认画质前的故障复测

2026-12-26，PLK110（Android 17、ARM64）安装 `1.0.7+1` Release，`versionCode` 为 `1000701`。手机上的 `base.apk` 与构建产物 SHA-256 一致，前 16 位为 `5e84fe379adec79b`。本轮复测沿用旧版失败的两集，和随机抽样分开统计。

| 样本 | 播放器与系统观测 |
| --- | --- |
| 《诚信第一，我在都市找老赖们收债》第 26 集 | 核对集号后，1080P 画面从 0:00 推进至 0:10、0:26、1:12，总时长 2:09。0:26 采样时进程 PSS 为 267.4 MiB。 |
| 《和离后我带女儿横扫魔域》第 32 集 | 从选集面板进入，一度显示剩余 6 秒的自动重试倒计时。重试后以 1080P 播至 0:18，切到 720P 后继续至 0:33，总时长 0:53。对应两次采样的 PSS 为 275.6 和 259.1 MiB。 |

播放期间，上述采样均只有一个 `c2.qti.hevc.decoder`。PSS 取自 `dumpsys meminfo`，解码器取自 `dumpsys media.resource_manager` 中当前进程的活动资源。采样包含视频表面、图形缓冲和运行时开销。两个清晰度的单次读数无法量化切档带来的内存变化。

#### 1.0.6 对照结果

2026-12-26 在 Android API 35 x86-64 模拟器上运行 Debug 集成测试，随机抽取红果官方短剧和漫剧。下表记录同一轮测试，首集、后续集和官网入口分别统计。当时只使用旧版 GET 取址，每个频道在首个后续集失败后停止抽样。

| 检查 | 结果 |
| --- | --- |
| 实时榜单首集 | 《大侠刘海柱》和《六零小福星第七季》分别在 9,405 ms 和 8,536 ms 起播，均播放超过 12 秒，解码时长与发行时长相符。 |
| 推荐首集连续滑动 | 前划三次、回划一次、再前划一次，全部复用预取会话，耗时依次为 617、1,245、532、639、582 ms。最后观察的 3 秒内未再次缓冲。 |
| 官网分集入口 | 《她那么骄》和《一场酒席，映出全村人的心意》第 2 集均匹配到官网页面，均未公布独立 MP4。 |
| 后续集解码 | 《诚信第一，我在都市找老赖们收债》第 26 集和《和离后我带女儿横扫魔域》第 32 集均失败。冷却结束后取址仍为空，播放位置和缓冲均为零。 |

#### 早期设备测试

早期核对 `assets/catalogs` 中的 20 个红果短剧文件和 19 个漫剧文件时，均为 10 秒公开预览。相同网址后来可能提供更长版本。PLK110 的一次 Profile 联测从两个目录各取一个样本，短剧（360×640）和漫剧（640×360）分别在 1,543 ms 和 1,476 ms 起播。两个样本均使用 `mediacodec`，验证了暂停、拖动、播放至结束、下载校验和离线解码。该机还通过了 11 项 ARM64 Rust 原生测试，当时的并发测试要求 8 个不同的 Range 同时到达本机测试服务。1.0.7 曾把移动端预取上限调为 4，以上实测数据来自旧版。

在 PLK110 真机（Android 17、ARM64）上，1.0.5+1 Profile 构建按顺序播完了 101 个各自编码的 2 秒竖屏 CENC 样片（720×1280）。样片在计时前已传到手机。播放器复用同一个 `Player`，每集均报告 `mediacodec-copy`。第 50 集触发一次 Flutter 模拟内存压力。第 100、101 集采样时，`dumpsys media.resource_manager` 各显示一个 `c2.qti.avc.decoder`，退出播放器后为零。101 集均有完成记录，退出后 104 个播放和预取地址逐一返回 HTTP 404。

| 采样点 | 播放前 | 第 1 集 | 第 20 集 | 第 40 集 | 第 60 集 | 第 80 集 | 第 100 集 | 第 101 集 | 退出后 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 进程 PSS（MiB） | 324.0 | 358.1 | 361.6 | 363.1 | 362.7 | 368.5 | 369.9 | 369.5 | 323.8 |

以上为单次 `dumpsys meminfo` 采样，包含测试框架和图形资源。线上剧集可用性与长期内存趋势需要单独验证。

同一台 PLK110 的 Profile 构建另测了两部 FlickReels 作品中已收录的 12 和 19 集正片。每集单独打开并播放到 12 秒。复用清单时，31 集均为 1080×1920、`mediacodec-copy`，每次卸载都收到了释放回调，本机清单端口均已关闭。最后一次卸载 6 秒后，进程 PSS 为 335.9 MiB，活动视频解码器为零。联合测试期间 Android 仍报告了 4 条未调用 `release` 的资源警告，尚未确认来源。

| 起播测量 | 集数 | 中位数 | P95（最近秩） |
| --- | ---: | ---: | ---: |
| 直接打开远端清单 | 25 | 11,963 ms | 19,924 ms |
| 复用清单，同一批分集 | 25 | 6,204 ms | 9,570 ms |
| 复用清单，全部收录正片 | 31 | 5,928 ms | 9,570 ms |

远端清单基线在第 25 集样本后中断。系统日志显示测试 Activity 退出并在同一进程内重新启动，随后 `libmpv` 线程收到 `SIGSEGV`。两轮分时进行，网络和服务端响应时间可能不同。此处仅统计逐集起播，未测量完整剧集的全程观看时间。

同机另跑 `SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true`，两部正片分别完成 11 和 18 次自动接播，29 次均接管 `index.m3u8`。从上一集完成事件到下一集视频输出就绪且进度开始推进，中位数为 228 ms，P95 为 2,000 ms，最大值为 2,797 ms。31 集都写入完成记录，退出后 31 个清单端口均已关闭。播放期间逐集采样到一个 `c2.qti.avc.decoder`，进程 PSS 为 342.9–382.1 MiB。两部作品退出后的解码器数量均为零，PSS 分别为 313.4 和 313.8 MiB。

上述 Profile 数据采集于 Android 视频引用修复前。另在 Windows x64 上用应用解析的本机 HLS 清单依序读取 358 个分段，交给 FFmpeg 解码音视频至片尾。首轮遇到网络中断和测试超时，保留通过的 12 集并补测余下 19 集。合计 31 集、862,172,136 字节，逐集字节数和 SHA-256 与片库一致，单集解码时长与片库时长的最大差值为 61 ms。

修复后在 PLK110 上用 Profile 包复测暂停切换 720P → 360P → 720P、退出重进及 4 集 CENC 连播。记录到 5 次 `newGlobalRef` 和 5 次 `deleteGlobalObjectRef`。这轮日志也出现了 Android 限流丢行提示，不能仅凭日志计数判断长期内存行为。

修复后再跑两部公开正片的自动接播测试，29 次均接管预取清单，其中 22 次低于 300 ms，中位数为 227 ms，P95 为 2,836 ms，最大值为 3,244 ms。31 集均写入完成记录，本机清单端口全部关闭。逐集采样到一个硬解码器，PSS 为 340.7–384.0 MiB。退出两部作品后解码器均为零，PSS 分别为 346.0 和 345.0 MiB。接管清单时，首个分段仍有可能正在下载。

同机安装 1.0.5+1 ARM64 Release 包（SHA-256 前 16 位 `3f0ec876989549d6`），通过接力链接从正式入口打开 3 次正片，覆盖冷启动、返回剧场再退出和快速连续返回后重开。两次 `MainActivity` 销毁至重建分别相隔 129 ms 和 111 ms，三次均在同一进程内播放，状态栏和导航栏均隐藏，未复现基线崩溃。每次播放采样到一个硬解码器。两次返回剧场约 7 秒后，解码器均为零，进程 PSS 分别为 244.7 和 277.3 MiB。最后一次播放期间 Android 仍报告了两条未调用 `release` 的警告。

用临时 Profile 诊断包重复以上操作，`StrictMode.VmPolicy.Builder.detectLeakedClosableObjects()` 捕获到一次 `InsetsSourceControl` 警告，堆栈经过 Android 的 `SurfaceControl.finalize()`。同轮视频输出创建和销毁各 3 次，JNI 全局引用创建和删除也各 3 次。该堆栈只定位了诊断包中的这一次警告，无法确认此前未记录堆栈的警告是否同源。

在 Android 17 x86_64 模拟器（720 × 1600，SwiftShader）上使用 1.0.4 通用 Release APK（构建号 6，SHA-256 前 16 位 `b941a91bfe04438e`）以 1080P 播放《极限营救，谁也别碰我女儿》。在同一进程内拖动第 1 集进度条，恢复播放并自动接播第 2 集。下表记录 `dumpsys meminfo` 的 `TOTAL PSS`，以及 `dumpsys media.resource_manager` 中属于该进程的活动视频解码器数量。

| 采样点 | PSS（KiB） | 解码器 |
| --- | ---: | ---: |
| 首页 | 159565 | 0 |
| 第 1 集 0:25 / 2:29，暂停 | 176302 | 1 |
| 第 1 集 1:45 / 2:29，暂停 | 179906 | 1 |
| 第 1 集 2:06 / 2:29，暂停 | 179878 | 1 |
| 第 2 集 0:08 / 2:22，暂停 | 178624 | 1 |
| 退出播放器 7 秒后 | 179989 | 0 |

播放期间采样到的解码器均为 `c2.goldfish.hevc.decoder`。数据来自单次模拟器运行，包含整个进程的内存，无法单独推算缓存占用或真机硬解性能。

在相同模拟器配置下，1.0.4 x86_64 Release 测量包（4011，SHA-256 前 16 位 `b550885af537b254`）通过接力链接打开《搭讪之王》第 1 集，连续两次上滑到第 3 集，拖至片尾附近并自动接播第 4 集，再上滑到第 5 集。以下数据取自同一进程，采集时尚未加入同剧切集立即显示海报的调整。

| 采样点 | PSS（KiB） | 解码器 |
| --- | ---: | ---: |
| 第 1 集 0:27，暂停 | 191352 | 1 |
| 第 3 集 0:01，暂停 | 188536 | 1 |
| 第 4 集 0:06，播放中 | 192092 | 1 |
| 第 5 集 0:03，暂停 | 187300 | 1 |
| 退出播放器 7 秒后 | 183714 | 0 |

同配置下，4011 测量包（SHA-256 前 16 位 `86c617f3ec65783a`）通过接力链接冷启动，打开《搭讪之王》第 1 集。时间轴显示 `0:27 / --:--` 时连续上滑两次，第 3 集从片头开始播放。将第 3 集拖至 1:46 / 1:57 后，播放器自动接播第 4 集。退出后，历史记录显示第 4 集 0:44。下表为同一进程的采样结果。

| 采样点 | PSS（KiB） | 解码器 |
| --- | ---: | ---: |
| 第 3 集 0:14，播放中 | 180497 | 1 |
| 第 4 集 0:33，播放中 | 188566 | 1 |
| 退出播放器 7 秒后 | 182840 | 0 |

### Android 真机测量

在 PLK110（Android 17，ARM64）上用 Release APK 播放《宝鼎少年传》1080P。每轮在同一进程内从第 1 集滑到第 2 集，再滑回第 1 集。每次滑动后等待 12 秒，退出播放器后等待 7 秒。下表为 `adb -s SERIAL shell dumpsys meminfo com.blue.sableen` 的 `TOTAL PSS`，单位为 KiB。

| 构建 | 首页 | 第 1 集 | 第 2 集 | 返回第 1 集 | 退出播放器 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1.0.3（2004） | 190310 | 343881–363445 | 352270 | 356630 | 236533 |
| 1.0.4（2006，`nextjson` 0.1.5） | 233903 | 263664 | 264006 | 266480 | 238655 |
| 1.0.4（2006，`nextjson` 0.1.6，1×） | 235582 | 269098 | 269137 | 272985 | 242390 |
| 1.0.4（2006，`nextjson` 0.1.6，1.5×） | 230079 | 267372 | 268166 | 266207 | 237201 |

表中两个 2006 测量包均在加入同档备用地址前构建。0.1.5 和 0.1.6 包的 SHA-256 前 16 位分别为 `ae51315e30c1089a` 和 `eaf9722cdf53bc39`。以下真机帧间隔和解码器记录也对应 `eaf9722cdf53bc39`。

与 2004 相比，0.1.6 测量包在 1× 下两次切集后的 PSS 分别低 81.2 和 81.7 MiB，退出后高 5.7 MiB。不同轮次的续播位置、首页与首集采样时刻有差异。另一次冷启动中，0.1.6 包的首页 PSS 在第 7、15、30 秒分别为 227373、197546、196667 KiB，`.apk mmap` 从 71413 降至 38045 KiB。首页比较需固定冷启动后的等待时间。

用 `adb -s SERIAL shell dumpsys SurfaceFlinger --latency LAYER` 读取播放器 SurfaceView 的实际呈现时间。0.1.6 包在 1× 下的三段播放样本中，帧间隔中位数均约为 33.2 ms，超过 50.5 ms 的间隔依次为 0/61、0/62、1/61。短时样本只覆盖该机型和片源。[播放集成测试](../integration_test/playback_test.dart) · [布局与手势测试](../test/playback_presentation_test.dart)

PLK110 使用 1.0.4 ARM64 Release 测量包（2011，SHA-256 前 16 位 `a29fefb666b999a4`）播放《魔神人生:弃子问天第三季》时，从第 1 集连续两次上滑到第 3 集。同一进程在第 1 集和第 3 集播放期间分别采得 280585 和 285338 KiB PSS，两次均为一个 `c2.qti.hevc.decoder` 实例。第 3 集随后出现中断并进入重试。该包早于重试期间允许滑动切集的修复。

### Android 模拟器测量

通用 APK（SHA-256 前 16 位 `6f591c6ca2cbbc32`）在 Android 17 x86-64 模拟器上以 1× 播放《搭讪之王》1080P。冷启动 15 秒后采集首页 PSS，打开分集或切集后等待 12 秒，在播放中采样，随后暂停核对集数。退出播放器后两次采样均无活动解码器。模拟器使用 SwiftShader，`dumpsys meminfo` 的 `Graphics` 项为 0，数据仅用于同一模拟器环境的回归比较。

| 指标 | 首页 | 第 1 集 | 第 2 集 | 返回第 1 集 | 退出 7 秒 | 退出 20 秒 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| TOTAL PSS（KiB） | 164162 | 175201 | 175256 | 176525 | 170622 | 169646 |

## 原生 CENC

在剧单分集及相应加密清晰度记录中配置媒体 HTTPS `url`、字节数 `bytes`、密文 `sha256` 和片方 HTTPS `clearKeyUrl`。Rust 从 `tenc` 读取并去重 KID，向端点提交 `type` 为 `temporary` 的 JSON POST。授权端点需返回 `keys` 数组，元素为 `kty` 等于 `oct` 的 JWK，`kid` 和 `k` 使用无填充 base64url。[剧单验证](../rust/src/api/library.rs) · [授权实现](../rust/src/cenc/license.rs)

原生代理支持非分片 MP4、`cenc` AES-CTR、`stbl` 内联 `senc`、8 或 16 字节 IV，以及整样本和子样本加密。代理根据 `frma` 恢复编码标识，并以等长 `free` 盒替换保护信息和相应辅助表，保留字节偏移。[MP4 与字节范围实现](../rust/src/cenc/)

### 红果 App 按需播放

排查 1.0.7 的后续集取址问题时，对照了 [beilunyang/openhongguo 的 7df167c](https://github.com/beilunyang/openhongguo/tree/7df167c9572e7c12ed00f009bb212190eb7175f6) 和 [zfdang/hongguo-open-player 的 a97ce02](https://github.com/zfdang/hongguo-open-player/tree/a97ce029484ef74943778523e6ea6f975a3961ec)。旧 GET 路径在固定短剧第 26 集两次收到空响应。同集改用新版请求后拿到五档清晰度和 129,467 ms 片长。随后并发读取媒体时另遇到 TLS 握手失败。因此回归分开检查取址、分段读取和实际解码，只有播放器输出画面并推进进度才算播放成功。

前台播放与预取按访客、分集和代理路径合并取址请求，已校验的模型缓存使用相同的条件。带凭据的代理路径不参与共享和缓存。每个调用者独立选择清晰度并获得自己的播放令牌。共享请求结束后立即移除，后续请求可命中模型缓存或重新取址。[请求合并](../rust/src/hongguo/api.rs)

原生客户端打开缺少内置地址的首集时，先检查官网播放器页面。非首集在前台取址收到空响应、本地冷却或没有兼容片源时，也可检查官网。仅允许 `hongguoduanju.com` 上的 HTTPS 地址，禁止页面跳转，每页最多读取 1 MiB。客户端核对 `accessibleEpisodeTargets` 的分集 ID、公开状态、集序、剧目归属及 JSON-LD 中双向关联的 `TVEpisode` 和 `VideoObject`，仅接受页面明确给出的对应分集 360P MP4。摘要缺失时使用 `publicVideoSeo.durationSeconds`。未公开的地址不会根据别名推算。[公开片源校验](../lib/hongguo_public.dart)

分季作品同时列出剧集和季时，分集必须归属当前季，且分集和季须指向同一个系列。相同页面共享请求，解析结果在内存保留 3 分钟，最多 24 页。拒绝访问和无效元数据在此期间不重复请求。网络中断或超时会立即移除对应请求，后续前台操作可重新加载。清理缓存或系统内存不足时释放页面缓存。

完整分集列表加载失败且没有已知可播分集时，可临时打开已核验的官网首集。该结果不写入完整分集缓存，也不会代替指定的其他集或将首集视为多集剧的剧终。

部分官网分集页提供网页播放器，未公开独立媒体文件。前台取址会核对分集 ID、别名、JSON-LD 的 `WebPage` 和 `BreadcrumbList` 中的剧目地址、分集地址与集序。播放失败或冷却时，用户可点击按钮打开核对过的官网分集页。无法核对时只提供剧目详情入口。应用不会自动打开网页，也不会将网页地址交给解码器。

原生播放器直接读取兼容的复用 MP4。取址会跳过 ByteVC2，并继续寻找兼容清晰度。有同集公开预览时，播放器可在没有兼容正片的情况下回退播放。片长用于播放元数据，App 取址的文件大小上限为 512 MiB。ByteVC2 转换由离线剧单维护工具完成。[片源筛选](../rust/src/hongguo/playback.rs) · [预览回退](../lib/native_stream.dart)

原生分集查询首先核对官网详情页的 `vid_list` 与同一剧集的结构化集数。官网列表缺失、含不透明别名或无法通过校验时，客户端复用访客会话请求签名的 App 详情。App 响应须提供匹配的剧集 ID、完整的集数与有效的集序。分集 ID 和集序均须唯一。禁播分集保留在发行顺序中，已核验的独立正片仍可使用。响应体为空时同一会话立即重试一次。[官网详情解析](../rust/src/api/discovery.rs) · [App 分集校验](../rust/src/hongguo/api.rs)

播放取址优先使用 7.4.3.32 客户端格式向 `/novel/player/multi_video_model/player/v1` 发送 gzip POST。请求体通过 `mixed_video_id_map["1004"]` 指定当前分集，`device_level` 固定为 1，避免服务端统一下发 ByteVC2。查询字段顺序、编码和压缩后的原始请求体参与签名。Rust 以真实设备布局生成 `x-medusa`，设备风险标志保持全零；`x-helios`、`x-khronos` 与 `x-ss-stub` 随请求发送，不携带旧的 `x-argus`、`x-ladon` 或 `x-gorgon`。查询串按参考客户端保持 `_rticket` 原位置，并只调整毫秒偏移以选择已实现的 V5 摘要分支。空响应使用新签名重试一次，间隔 300 ms；随后以原有 7.4.3.32 布局回退到 `video_tab` GET，依次尝试 `api5-normal-sinfonlineb`、`api5-normal-hl` 和 `api5-normal-lf`。两种响应均解析 `data.video_model_data[分集 ID].video_model`、`data["1004"][分集 ID].video_model` 或 `data[分集 ID].video_model`。Rust 在内存中缓存最多 64 集的原始模型，保留 180 秒，按访客安装记住可用 GET 域名 600 秒。接口的 301/302/303/307/308 跳转仅跟随到 `fqnovel.com` 或 `snssdk.com` 的 HTTPS 主机，最多 4 次。同档优先选择 H.264，其次 HEVC，跳过 ByteVC2。媒体会话遇到不可恢复的启动错误时清除该集缓存。

访客注册、App 搜索与分集详情分别维护进程级冷却，默认 60 秒。播放取址按访客安装记录冷却，默认 5 秒。所有取址响应均为空、HTTP 429 或业务拒绝会启动播放冷却。服务端给出的 `Retry-After` 更长时，以较长时间为准，并发请求不能缩短已生效的等待。HTTP 401 和 403 立即终止当前请求，附带的 `Retry-After` 仍会限制后续请求。新注册 15 秒内的安装若遇到全空响应，会先等待 1.5 秒重试一次。[冷却处理](../rust/src/hongguo/cooldown.rs)

预热和分阶段预取均不会轮换访客。前台取址在已有访客遇到 `EMPTY_RESPONSE`、空播放响应冷却或指定会话错误（`110001`、`263175`、`263176`）时可更新一次访客会话，最小间隔为 30 秒。明确的 HTTP 429、其他 `Retry-After` 或本地冷却不触发换访客。`RATE_LIMIT_COOLDOWN` 会暂停相关的后台取址。每个预取条目只因冷却结束重新排队一次。前台对明确的 1 至 120 秒等待只安排一次定时重试，界面显示「正在重新加载」。等待期间不显示错误或倒计时。更长的冷却由原生层继续执行。已准备的会话、官网 MP4 和离线文件仍可用。[访客会话](../lib/hongguo_playback.dart) · [原生片源准备](../lib/native_stream.dart)

多档片源默认以短边 540 像素选档。前台、预热和阶段性预取使用同一偏好。清晰度面板显示短边和实际宽高。手动切换必须精确匹配，新片源准备失败时继续使用原片源。后续分集缺档时选下一个较低档，若全部更高则选最低档。退出播放器后清除本次偏好。单档官网视频、指定的离线文件和预览保持原规格。[片源筛选](../rust/src/hongguo/playback.rs) · [清晰度面板](../lib/video_quality.dart)

准备加密媒体时，若主地址连接中断、超时、文件暂不可用或无法提供所需的字节范围，客户端可尝试一次片方提供的同档备用 HTTPS 地址。初始探测仅允许从 `*.qznovelvod.com` 到 `*.bdcgslb.com` 的一次 HTTPS 302 跳转，其他目标不会交给会话；每次换地址都重新解析系统代理，并使用新的一次性令牌，所有地址共用 30 秒准备时限。已建立的读取会话遇到 301/302/303/307/308 时，可在 `*.qznovelvod.com`、`*.fqnovelvod.com`、`*.douyinvod.com` 与 `*.bdcgslb.com` 的 HTTPS 地址间跟随最多 4 跳，访问拒绝、`Retry-After` 和空响应不视为跳转。跨主机跳转不再发送原 `If-Match`，但响应仍须通过强 ETag、范围、编码和长度校验。媒体连接使用浏览器形状的 TLS ClientHello，避免 CDN 在并发范围握手时以 TLS 解码告警拒绝连接。收到 HTTP 403、429 或带 `Retry-After` 的错误响应时，本次准备不会切换地址。[请求与错误分类](../rust/src/http.rs) · [会话管理](../rust/src/hongguo/api.rs)

在 PLK110 上播放《宝鼎少年传》第 1 集时，`adb shell dumpsys media.resource_manager` 显示 1920×1080、1280×720、960×540、854×480 和 640×360 五档均使用 `c2.qti.hevc.decoder`。使用 `nextjson` 0.1.6 的 2006 包逐档切换时保持暂停在 1:51。第 2 集沿用 360P，退出 7 秒后该进程已无活动解码器。重启后再打开第 2 集，清晰度恢复为 1080P，倍速保留为 1.5×。

在上述模拟器上，`6f591c6ca2cbbc32` 播放《搭讪之王》第 1 集时，依次切到 720P、540P、480P 和 360P，五档均暂停在 0:38。`c2.goldfish.hevc.decoder` 输出尺寸与面板一致，第 2 集沿用 360P，退出 7 秒后该进程已无活动解码器。此前的通用包 `d86ad7b91023dfc2` 在首次切到 480P 失败时保留 540P 的 0:16，重新选择后切换成功。

原生在线回归使用《搭讪之王》第 1 集（`7706112726304558105`）和第 2 集，确认默认 540P，在 12 秒处暂停并依次切换到 1080P、720P、540P、360P，恢复播放后检查切档失败时原片源继续播放、切换到 480P、原会话撤销及下一集沿用选择。备用地址测试先从片方当前提供的档位中选取清晰度，再用本机已关闭的代理端口模拟主地址断连，核对同档位备用地址和会话释放。运行时需保持应用在前台，片源需提供相应档位和备用地址。测试 Android 时，将 `windows` 替换为 `flutter devices` 中的设备标识。

```powershell
flutter test -d windows --dart-define=SABLEEN_VERIFY_LIVE_QUALITY=true '--name=Live Hongguo (quality|mirror)' integration_test/playback_test.dart
```

原生端将分集列表缓存 12 小时，最多保留 12 部作品。播放进度、收藏和最近搜索记录保存在本机。Web 版使用剧单中的公开预览和已核验片源，清晰度取决于每集提供的媒体文件。

```powershell
$fixture = (Resolve-Path rust/tests/data/cenc-av.mp4).Path
flutter test "--dart-define=SABLEEN_CENC_TEST_FILE=$fixture" --name="Native theater|Consecutive swipes|Swiping during a retry" integration_test/playback_test.dart -d windows

$env:SABLEEN_HONGGUO_LIVE_EPISODE = "7706514645208534041"
cargo test --manifest-path rust/Cargo.toml hongguo:: -- --ignored --nocapture
```

在线测试使用临时访客安装资料。`live_anonymous_playback_decodes` 输出可用档位和选中的短边像素数，并调用 FFmpeg 解码本地代理输出的前 3 秒音视频。默认从 `PATH` 查找 `ffmpeg`，也可用 `SABLEEN_FFMPEG` 指定可执行文件路径。

Rust MP4 回环代理为每个响应发送 `Connection: close`，并在发送完成或上游读取失败后关闭连接。GET 和 HEAD 保留字节范围与响应长度语义。离线回归让客户端请求持久连接，让第二个媒体块持续返回 HTTP 302，并核对重试次数、客户端收到的提前 EOF，以及新连接能否从同一会话读取有效范围。`live_anonymous_proxy_rewrites_the_container` 检查完整响应长度和 MP4 结构。Flutter 集成测试启用播放器的持久连接选项，验证静默片源和临时取址失败后会在有界重试内恢复解码并保留倍速。

## Web 部署

Web 发行目录包含 Flutter 前端、Rust Wasm 和离线应用外壳。Flutter 构建完成后运行 `sableen-ci stage-web build/web`，生成 Service Worker 和资源摘要。部署时使用 HTTPS、HTTP 字节范围请求和 `application/wasm`，并配置 `Cross-Origin-Opener-Policy: same-origin` 与 `Cross-Origin-Embedder-Policy: credentialless`。[Web 构建工作流](../.github/workflows/stable.yml) · [离线资源打包](../tool/ci-rs/src/web.rs)

Service Worker 对播放请求使用 `credentials: omit` 和 `cache: no-store`。跨域正片和 HLS 分段需要支持匿名 CORS，跨域下载还需要公开 `Content-Range` 响应头。红果公开的 360P 预览允许视频元素直接嵌入，浏览器会限制脚本读取响应内容，也可能一次读取完整片段。[媒体请求策略](../web/sableen-stream.js)

接管预缓冲的 MP4 时，播放器取消尚未完成的预取请求，将完整的数据块交给 Service Worker，并为当前视频元素启用匿名 CORS。浏览器可从片头末尾接续读取网络数据。切换至常规片源时清除该属性，保留公开预览的直接嵌入方式。浏览器在首次报告进度前发生媒体错误时，播放器检查当前元素的错误状态，最多重试两次。错误后的最后一次进度事件不会取消重试。[浏览器视频元素](../lib/web_video.dart)

### Chrome 回归

2026-12-26，`1.0.7+1` Web Release 通过 47 项打包资源及 82 项离线资源的校验。首轮离线测试中，流媒体 Service Worker 仍控制页面，离线 Worker 在 120 秒内没有接管。测试改为先返回剧场、释放测试音频，再安装离线 Worker，保留原超时和断言，连续两轮通过。此测试验证空闲时的接管，未验证持续播放时的热更新。

样片在 51% 和 81% 两处测得后三集的连续预取量分别为 1.5、1、0.5 MiB 和 2.5、2、1.5 MiB。第 2 集接播时从第 2,621,440 字节继续请求。双向切集、切档、下载、离线播放和画中画通过。另随机检查了三部短剧和三部漫剧的官网首集，实际尺寸分别为 360×640 和 640×360。Web 抽样不覆盖 App 按需片源。

在项目根目录运行 Chrome 回归。脚本加载正式 Web 构建，在启动播放器出现时通过「剧场」按钮进入目录。连续搜索检查等待编辑器恢复文本，并用固定的榜单和搜索响应验证两次查询。Android 冒烟测试通过系统返回退出启动播放器，然后验证剧场频道。[Chrome 测试](../tool/ci/web.cjs) · [Android 测试](../tool/ci-rs/src/android.rs)

升级时，Service Worker 按清单逐批校验并写入新版缓存，每批最多 8 个文件、合计不超过 8 MiB，单个超限文件独立处理。安装失败时清理新版缓存，旧版继续提供服务。新旧缓存共存期间需要足够的站点存储空间。

打包工具把离线资源清单对应的 Worker 文件名写入 `version.json` 的 `offline_worker` 字段。已有离线缓存的用户点击「更新并刷新」时，应用从该 URL 注册新版 Worker，等它激活后再刷新。部署时应随发行包一起上传 `version.json` 及其指向的 Worker 文件。

更新测试先安装只缓存 `index.html` 的旧版 Service Worker，并在固定脚本 URL 保留这份旧脚本。脚本模拟 GitHub 先发布、站点随后部署，核对两次 `version.json` 响应，再通过「更新并刷新」安装发行包中的新版 Worker。测试核对接管页面的脚本、新文档、缓存替换和断网进入剧场。失败时可查看 `Update request`、`Worker error` 和 `Worker transitions`。

```sh
npm ci --prefix tool/ci --ignore-scripts
SABLEEN_VERIFY_PLAYBACK=false node tool/ci/web.cjs build/web
```

在同一终端中运行以下命令，验证两个频道的公开预览解码、单档清晰度、跨作品倍速和浏览器支持时的画中画。

```sh
SABLEEN_VERIFY_PLAYBACK=false SABLEEN_VERIFY_PREVIEWS=true node tool/ci/web.cjs build/web
```

仅检查红果官网播放时，将 `SABLEEN_VERIFY_PREVIEWS` 设为 `only`。每次从两个频道各随机抽取三部，正片播放到第 12 秒后检查播放器控件。

未启用片方正片审计时，Web 工作流在解压后的发行包副本中生成横竖屏样片，重新计算离线资源摘要。Chrome 在首集的 51% 和 81% 处检查后续三集的字节范围是否连续增长。此时样片以 0.25× 播放，测试确认取样仍在当前集和目标阶段内，再恢复 1×，核对自动接播时第 2 集是否从已缓存的末尾继续请求。测试还覆盖双向滑动、选集、暂停切档、续播、下载文件的 SHA-256 和断网重开后的实际解码尺寸。临时副本在测试结束后清理。要在本地复测，将 `sableen-ci` 和支持 `libx264`、AAC 的 FFmpeg 加入 `PATH`。片方正片验收仍需已核验的片方清单。[样片生成](../tool/ci/web-playback.cjs) · [浏览器回归](../tool/ci/web.cjs)

```sh
node tool/ci/web-playback.cjs build/web
```

### 本地 Web 服务

`sableen-media-core` 使用 `#![no_std]`，禁止 `unsafe`，依赖 Rust 自带的 `core` 和 `alloc`。[区间核心](../rust/media-core/src/lib.rs)负责 HTTP 字节范围和有界分块。[MP4 索引](../rust/media-core/src/mp4.rs)借用 `moov` 中的样本表，按需读取样本大小，建立 CENC 区间索引并计算音视频预取边界。文件、网络和密钥处理由原生层负责。Web 服务共用字节范围解析器，用元数据和静态切片回复小范围 HEAD 请求。

本地服务提供静态资源、实时榜单、搜索和演职员接口。默认监听 `127.0.0.1:8080`，可用 `SABLEEN_LISTEN` 覆盖。生产部署可在应用的同一 HTTPS 站点转发 `/api/discovery`、`/api/search` 和 `/api/series/{id}/cast`。Web 搜索依赖官网索引，接口不可用时保留本机匹配项。可选的 `SABLEEN_MEDIA_DIR` 指向获准分发的媒体目录，服务通过 `/authorized-media/` 提供只读 MP4 与 Range 请求。[Web 服务](../rust/src/bin/web.rs)

```sh
cargo run --release --locked --manifest-path rust/Cargo.toml --features web-server --bin sableen-web -- build/web
```

## 片源交付与验收

授权内容清单通过 `SABLEEN_PUBLISHER_FEED` 指向可直接访问的 HTTPS 地址。清单顶层包含整数 `version`（`1`）和 `episodes` 数组。每集记录 `seriesId`、`episodeId`、从 1 开始的 `episodeNumber`、正片时长 `durationMs`，以及包含 HTTPS `url` 和 `sha256` 的 `files` 数组。清单应保留发布顺序和既有 ID，覆盖发布方标注的全季集数。完整片源审计要求每集至少一档 Full HD，并覆盖剧单记录的各档清晰度。供 Web 播放的文件优先交付 H.264，支持 HTTP 206、匿名 CORS 和 `Content-Range` 响应头公开。[清单结构](../tool/publisher_feed.py)

```sh
python tool/publisher_feed.py inventory publisher-inventory.json
python tool/publisher_feed.py check
python tool/refresh_catalogs.py
python tool/ci/check_streams.py --require-episodes --report source-measurements.json
```

`check_streams.py` 依赖 curl、FFmpeg 和 ffprobe，核对集序、字节数、SHA-256、时长、分辨率和片尾解码。单剧验收可在库存导出、导入和复核时传入 `--series SERIES_ID`。另可用 `check_flickreels.py --check-catalog` 离线检查原生 HLS 记录，或指定 `--series SERIES_ID --episode NUMBER --report REPORT.json` 实测某一已收录分集。`audit_public.py --report REPORT.json` 记录官方入口、时长、解码数量以及文件各位置 HTTP 206 内容的对照结果。[片源检查器](../tool/ci/check_streams.py) · [HLS 验收](../tool/ci/check_flickreels.py) · [公开入口检查](../tool/ci/audit_public.py)

剧单维护可使用 `--season-metadata` 刷新已核对的系列和季序，使用 `--guest-pages` 更新官网分集入口。对有解码器支持的 SDR ByteVC2 媒体，可以生成 H.264 兼容版本并复核帧数、尺寸和轨道时间。[剧单更新](../tool/refresh_catalogs.py) · [兼容编码转换](../tool/transcode_bytevc2.py)

[预缓冲回归](../test/playback_prefetch_test.dart)覆盖两档进度、跨季与换剧、连续跳集、预热失败恢复、容量限制及 HLS 重复请求。红果在线测试检查第 2 至第 4 集的会话创建顺序、接播和上滑时的会话复用、内存压力下的回收，以及退出后四个地址是否均已撤销。将 `DEVICE` 替换为 `flutter devices` 返回的设备 ID。

```sh
flutter test --no-pub test/playback_prefetch_test.dart
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PREFETCH=true --name="Hongguo reuses" integration_test/playback_test.dart -d DEVICE
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PREFETCH=true --dart-define=SABLEEN_VERIFY_LIVE_SEASONS=true --name="Live Hongguo index" integration_test/playback_test.dart -d DEVICE
```

原生 HLS 回归按发行版本 ID 打开 FlickReels 作品，播放首集至少 12 秒，再跳至片尾前 4 秒。额外传入 `--dart-define=SABLEEN_VERIFY_PREFETCH=true` 可在首集 51% 处再播放 12 秒，并检查接播时是否使用本机缓存清单。测试还检查进度记录、下载校验、并发打开和删除清理。在 Android 上还会核对离线清单只引用已校验的文件。运行时需要发行方接口和 CDN 可用。[播放集成测试](../integration_test/playback_test.dart)

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PUBLISHER_STREAM=true --name="Guest plays past ten seconds" integration_test/playback_test.dart -d DEVICE
```

全库检查加载应用实际使用的剧单，在每个原生发行版本中按集序检查正片。缺集时，测试列出该版本可选正片数和目录总集数并返回失败。在第一条命令中加入 `--dart-define=SABLEEN_VERIFY_LIVE_CATALOG=true`，可以同时核对当天热榜新增的短剧和漫剧。第二条命令重新获取已收录的全部 FlickReels 正片，逐集解码音视频至片尾，核对时长、字节数和 SHA-256。

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_FULL_CATALOG=true --name="Every catalog episode has a selectable full-length source" integration_test/playback_test.dart -d DEVICE
python tool/ci/check_flickreels.py --report full-episode-decode.json
```

要在原生播放器里逐集复测已收录的正片，运行下列命令。每集重新打开播放器，从挂载剧场开始，每 250 ms 检查一次。进度大于零、缓冲结束、视频宽度有效、时长误差不超过一秒且 `vo-configured=yes` 时记录 `startupMs`。当前片库要求每集播放到 12 秒。日志还记录解码器和是否使用本机清单。卸载后等待播放器释放回调，并检查本机清单端口已关闭。

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_ALL_FULL_MEDIA=true --name="Each available full episode plays in the theater" integration_test/playback_test.dart -d DEVICE
```

## 稳定版发布

推送到 `main` 后，[GitHub Actions](../.github/workflows/stable.yml) 会检查代码和片源配置，构建并验收 Android、Windows、Ubuntu 和 Web。全部通过后，工作流核对每个构建节点提供的 SHA-256，生成 `SHA256SUMS` 和构建来源证明，核对草稿上的全部附件，再公开发布。PR 仅运行检查。手动运行时需在 `main` 上选中 `publish_release` 才会发布。

标签使用 [pubspec.yaml](../pubspec.yaml) 的完整 Flutter 版本。将 `1.0.7+1` 改为 `1.0.7+2` 时，Android `versionCode` 从 `1000701` 递增至 `1000702`。同步更新 [鸿蒙清单](../ohos/AppScope/app.json5) 的 `versionName` 和 `versionCode`，CI 会校验这两个字段。构建号范围为 1–99。只改构建号时，Cargo 和 Podspec 保持 `1.0.7`。基础版本升级后可从 `+1` 重新计数。

已公开的同名版本会跳过，原有标签和附件保持不变。发布中断时，可重跑对应提交，继续上传同一提交下由 Actions 创建的草稿。已有标签必须指向该提交。发布前会再次确认 `main` 仍指向本次构建。旧构建不会取代较新完整版本的 Latest 标记。[Rust 发布工具](../tool/ci-rs/src/release.rs)

Android 发布需要仓库 Secrets `ANDROID_RELEASE_KEYSTORE` 和 `ANDROID_RELEASE_PASSWORD`，以及仓库变量 `ANDROID_RELEASE_CERT_SHA256`。密钥库别名为 `sableen`。模拟器用 48×32 样片逐集检查 101 集连播、解码和完成记录，再安装独立签名的通用 APK 检查目录。只有模拟器启动或通信失败会换机重试。Ubuntu 作业在干净的 24.04 容器中安装 DEB 及其依赖，检查 `libEGL.so.1` 和 `libGLESv2.so.2`，再安装 Xvfb 验证窗口。

macOS 发布需要将 Developer ID Application 的 PKCS#12 和密码保存为 `MACOS_CERTIFICATE`（Base64）与 `MACOS_CERTIFICATE_PASSWORD`。将 App Store Connect 的 `.p8` 私钥以 Base64 保存为 `MACOS_NOTARY_KEY`，并配置 `MACOS_NOTARY_KEY_ID` 与 `MACOS_NOTARY_ISSUER_ID`。打包脚本签署应用及内置组件，提交 Apple 公证，附上公证凭据，再通过 Gatekeeper 核验解压后的应用。[macOS 打包](../tool/ci/macos-package.sh)

配置好上述凭据后，将仓库变量 `SABLEEN_RELEASE_MACOS` 设为 `true`，即可在自动发布中加入 macOS。手动运行时用 `build_macos` 选择该平台。选中后，签名、公证和测试均为发布条件。`build_apple` 可独立启用 iOS 编译和模拟器测试，未签名的 iOS 构建不会上传到发行页。

设置仓库变量 `SABLEEN_REQUIRE_FULL_SOURCE_AUDIT=true` 或 `SABLEEN_PUBLISHER_FEED` 后，完整片源审计成为发布门槛。审计先检查全季覆盖，再按每批最多 200 集核验同一份授权清单。预检和分批报告分别见 `source-plan` 和 `source-measurements-*`。默认工作流使用 CENC 样片验证播放链路，启用片源审计后同时验证授权正片、各档清晰度及相应的在线和离线播放。[片源审计](../tool/ci/check_streams.py)
