<p align="center"><img src="assets/brand/sableen.png" alt="Sableen" width="76"></p>
<h1 align="center">Sableen</h1>
<p align="center"><a href="README.md">简体中文</a> · <a href="https://github.com/blueokanna/Sableen/releases">Releases</a> · <a href=".github/workflows/stable.yml">Build and release workflow</a></p>

Sableen is an independent, cross-platform client for browsing, searching and playing Chinese short dramas and animated series as a guest. Flutter provides the interface and playback controls. Rust handles public charts and keyword lookup, recommendations, catalog validation and media verification. Progress, favorites, recent searches and preferences are stored on the device.

The interface supports Simplified Chinese, Traditional Chinese, English and the system language setting. The bundled typography uses HarmonyOS Sans for Han characters and Google Sans for Latin letters and numbers. Settings also offers the platform font. Titles, genres and synopses appear as published.

<p align="center"><img src="docs/screenshots/windows-theater.webp" alt="Windows catalog with three recommendation channels, search and a two-column shelf" width="960"></p>

## Screenshots

The screenshots below show locally built Windows and Android applications.

| Android catalog | Animated series | Appearance settings |
| :---: | :---: | :---: |
| <img src="docs/screenshots/android-theater.webp" alt="For You and search on Android" width="256"> | <img src="docs/screenshots/android-animation.webp" alt="Two columns of animated series recommendations on Android" width="256"> | <img src="docs/screenshots/android-settings.webp" alt="Android layout, language, color and navigation styles" width="256"> |

| Portrait player | Video quality | Episode picker |
| :---: | :---: | :---: |
| <img src="docs/screenshots/android-playback.webp" alt="Android portrait player with the landscape shortcut, episode selector and timeline" width="256"> | <img src="docs/screenshots/android-quality.webp" alt="Android quality picker with five resolutions and 1080P selected" width="256"> | <img src="docs/screenshots/android-episodes.webp" alt="Android episode picker with range navigation, resume points and the current episode" width="256"> |

| Portrait playback on Windows | Episode side panel |
| :---: | :---: |
| <img src="docs/screenshots/windows-playback.webp" alt="Fullscreen Windows player showing a portrait video, 1080P, playback speed and the timeline" width="480"> | <img src="docs/screenshots/windows-episodes.webp" alt="Windows episode side panel showing ranges, source availability and playback progress" width="480"> |

## Features and catalog

| Feature | Behavior |
| --- | --- |
| Startup recommendations | Opening the app automatically plays the first episode of a recommended series. Startup prioritizes available full episodes, series you have not watched recently, and animated dramas. Your viewing and favorites guide genre matching. Swipe up or use the switch-title button during loading or the opening ten seconds of a full episode. Stay to continue in release order. The theater opens the catalog, where you can restart recommendations. |
| Catalog and search | Live-action and animated dramas are ranked separately by viewing history, genres and title terms. Posters show progress along the bottom edge. Returning from playback keeps the current order and scroll position. Tap Theater in the bottom bar to scroll to the top. Charts load at startup, then update on tap or pull-to-refresh. Search shows local matches first, then adds online results. |
| Playback handoff | Use the share icon on the player to share your current position. The receiving device can scan the QR code, enter the link, or use NFC on supported phones. Playback resumes in the shared episode at the captured position. |
| Episode selection and resume | Episodes and seasons autoplay in release order. After a finale the player selects another title with similar genres or title terms, favoring titles unseen in this session. The picker supports season and edition changes. |
| Swiping and buffering | A vertical swipe previews the title or episode. You can swipe during initial loading, episode changes and automatic retries. The player follows your latest selection. Once playback is stable, native clients can preload the start of the next upward swipe target. At 50% of a full episode, the player aims to buffer the first 30%, 20% and 10% of the next three episodes in autoplay order. At 80%, the targets rise to 50%, 40% and 30%. Coverage depends on bandwidth, cache limits and source support. |
| Video quality | Tap the resolution at the top right in portrait or in the bottom controls in landscape to see the available sizes. Switching preserves the playhead, pause state and speed. On native clients, Hongguo on-demand streams start at the highest available quality. Later episodes use the session preference or the next lower quality when available. The current stream stays active if the new one fails to load during preparation. |
| Playback controls | The timeline shows playback progress and the buffered range when available. Playback speed carries over to other titles and survives restart. Transient loading failures retry at the last position. Seek, adjust picture fit, use fullscreen or picture-in-picture, and import time-stamped comments. |
| Local records | History cards show the last episode watched and the playback position. Progress is saved by title, edition and episode, with up to 512 episode records and the last ten searches. |
| Offline downloads | Select an episode in the download panel. Open it from Downloads after byte count and SHA-256 verification. Native transfers support pause, resume, mirror retries and up to eight concurrent HTTP ranges for eligible files. Android can resume saved FlickReels episodes offline. |

The bundled catalogs index 1,596 episodes across 20 live-action titles and 6,804 episodes across 20 animated titles. The episode picker shows which sources are currently available. [Live-action catalog](assets/catalogs/hongguo.json) · [Animated catalog](assets/catalogs/comic.json)

The native player includes the following full episodes via public FlickReels HLS streams. Availability depends on the publisher. The episode picker labels previews. [Publisher media records](assets/publishers/flickreels.json)

| Title | Edition | Bundled full episodes |
| --- | --- | --- |
| The Lady from the Northeast Season 3 (少夫人来自东北3) | FlickReels | Episodes 1–12 |
| Reborn at 18: The Great-Grandma Takes Charge Season 5 (十八岁太奶奶驾到，重整家族荣耀第五部) | FlickReels, 103 episodes listed by the publisher | Episodes 1–19 |

### Playback shortcuts

| Action | Input |
| --- | --- |
| Previous or next episode | `↑` or `↓`, and `Page Up` or `Page Down`. Swipe vertically on a touchscreen. An early upward swipe on the startup recommendation changes titles. |
| Play or pause | `Space` or `K` |
| Seek back or forward by ten seconds | `←` or `→` |
| Toggle fullscreen | `F` or double-click the video |
| Open or close the episode picker | `J` |
| Show or hide playback controls | `C`, or tap around the center of the video |

## Interface and motion

The catalog, episode picker and player share Material 3 Expressive color, shape and motion. Controls stay hidden during autoplay. Pause or tap the video to bring them back. Portrait viewports place the episode picker and timeline at the bottom, while wide windows use a centered control card. Widescreen video keeps its aspect ratio and offers a landscape shortcut on phones in portrait. The video and episode picker avoid hinges reported by the system.

Playback controls and episode swipes use spring transitions. Posters follow an arc between the catalog and player. Routine episode and quality changes reuse the video surface. The interface respects the system reduced-motion setting and supports predictive back on Android. [Layout and rendering](docs/development.en.md#search-and-playback-layout) · [Android handset measurements](docs/development.en.md#android-handset-measurements)

## Installation

Obtain the package for the target platform from the release page. Official release assets include SHA-256 checksums. The Android APK uses the release signing certificate. [Releases](https://github.com/blueokanna/Sableen/releases)

| Platform | Distribution | Build or verification target |
| --- | --- | --- |
| Windows x64 | Inno Setup installer | Installation, asset verification and application launch |
| Android 7.0 and later | Universal APK | ARM64, ARMv7 and x86-64, with ADB installation |
| Ubuntu 24.04 x64 | DEB | Installation and launch on a clean Ubuntu system |
| macOS on Apple silicon and Intel | Notarized universal app ZIP | Extract the app and move it to Applications |
| Web | ZIP | Flutter frontend, Rust Wasm and offline application shell |
| iOS | Optional manual CI build | Simulator tests and an unsigned device build |

Local builds use Flutter `3.50.2`, Dart `3.14.2` and Rust `1.99.1`. Windows requires the Visual Studio desktop C++ workload, x64 Visual C++ runtime and Inno Setup 6. Android requires JDK 17, the project’s Android SDK and NDK, and Platform Tools for deployment. [Local builds](docs/development.en.md#local-builds) · [Toolchain setup](.github/actions/setup/action.yml)

## Media and data

Native clients use the complete episode list published on Hongguo’s website when it is available. If the site lacks a complete set of numeric episode IDs, the client requests App detail through the existing guest session. It verifies the series ID, declared count, episode IDs and sequence before caching the list. IDs are passed as strings to preserve precision. An empty App detail body gets one retry on the same session. Cached lists and bundled sources remain usable when a refresh fails. [Hongguo app playback](docs/development.en.md#hongguo-app-playback)

When on-demand lookup returns an empty body, a rate limit or a guest-session rejection, the client automatically rotates the anonymous guest device and retries the same episode, at most once per lookup and no more often than every 30 seconds. If rotation or the retry still fails, the player can fall back to a verified public preview of the same episode while preserving full-episode progress. Native playback supports publisher HLS, verified media files and publisher Clear Key endpoints. The local proxy decrypts and rewrites encrypted MP4 files. Temporary keys stay in memory, and loopback sessions close on episode change or exit. During preparation, a temporarily unavailable primary address can fall back to a mirror of the same rendition. [Publisher licenses](docs/development.en.md#native-cenc)

The Sableen service worker streams media without credentials and uses `no-store`. Full episodes support byte ranges. Autoplay can continue from the end of a prefetched segment, and swiping between episodes reuses the same video element. The browser can play public Hongguo previews directly. Explicit downloads use the site’s Cache Storage and play from local blobs. Clearing site data removes those copies. Previously downloaded encrypted native media still requires a connection for its temporary license. [Web deployment](docs/development.en.md#web-deployment)

## Development and releases

CI checks Rust and Flutter, fixture playback, platform builds and installation. Publication verifies package digests and generates build provenance. Configuring a publisher feed or enabling the full source audit also requires episode-by-episode coverage. [Build and media verification](docs/development.en.md) · [Workflow](.github/workflows/stable.yml)

## Licensing and third-party content

Sableen is an independent project unaffiliated with Hongguo and its operator. The repository license applies to project code. Third-party content and trademarks belong to their respective rights holders. Use of third-party content and services is subject to applicable law, platform terms and the scope of authorization. The project is provided under the terms of its license. [License](LICENSE) · [Issues and rights inquiries](https://github.com/blueokanna/Sableen/issues)
