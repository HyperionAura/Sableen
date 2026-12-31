<p align="center"><img src="assets/brand/sableen.png" width="76" alt="Sableen"></p>
<h1 align="center">Sableen</h1>
<p align="center">Short dramas and animated series · Flutter + Rust · 1.0.8</p>
<p align="center"><a href="README.md">简体中文</a> · <a href="https://github.com/HyperionAura/Sableen/releases">Downloads</a> · <a href="docs/development.en.md">Developer guide</a> · <a href="docs/development.en.md#android-prefetch-measurements">Device results</a></p>

Sableen lets you browse Hongguo short dramas and animated series as a guest. Start with a recommendation, search by title or genre, or resume the episode you last watched. Favorites, watch progress, recommendation preferences and recent searches stay on your device.

<p align="center">
  <a href="docs/screenshots/android-theater.webp"><img src="docs/screenshots/android-theater.webp" width="264" alt="Android Theater with channel tabs, search and a two-column poster grid"></a>
  <a href="docs/screenshots/android-playback.webp"><img src="docs/screenshots/android-playback.webp" width="264" alt="Android player showing the current episode, 540p and the playhead"></a>
  <a href="docs/screenshots/android-quality.webp"><img src="docs/screenshots/android-quality.webp" width="264" alt="Available pixel dimensions with 540p selected"></a>
</p>

## Start watching

1. **Find a show.** Swipe up during loading or the first ten seconds of a startup recommendation to try another title. Open Theater for daily picks, live-action dramas and animated series. Long-press a poster for the synopsis or pull down to refresh the charts.
2. **Pick an episode.** The episode panel shows release order, seasons, editions and saved positions. After the opening recommendation, vertical swipes change episodes. If you swipe several times in quick succession, the last selection wins. Autoplay follows the release order.
3. **Choose a resolution.** Tap the resolution in the top right in portrait or in the bottom controls in landscape. Multi-quality sources default to **540p**. The label uses the shorter edge, so it covers both 960×540 and 540×960. Manual changes last for the current session and preserve position, speed and pause state. If the new source fails to load, the original keeps playing.

By default, **For You** shows **four animated series and one live-action drama** in each group of five. It picks one season per series and uses watch time, favorites, recent impressions and quick skips to order the picks. If there are too few titles for a group, it shows the available selection. Both individual channels keep their full catalogs. Picks refresh daily, and returning to Theater restores your scroll position. **Play picks** draws a new opening title at random. [How recommendations work](docs/development.en.md#home-recommendations) · [Handoff and resume](docs/development.en.md#startup-recommendations-and-playback-handoff)

<details>
<summary>More Android screenshots · Animated series, episode selection and settings</summary>
<p align="center">
  <a href="docs/screenshots/android-animation.webp"><img src="docs/screenshots/android-animation.webp" width="264" alt="Posters and titles in the animated series channel"></a>
  <a href="docs/screenshots/android-episodes.webp"><img src="docs/screenshots/android-episodes.webp" width="264" alt="Episode ranges and the current selection"></a>
  <a href="docs/screenshots/android-settings.webp"><img src="docs/screenshots/android-settings.webp" width="264" alt="Appearance options in Android settings"></a>
</p>
</details>

### Buffering and recovery

The current episode gets priority. Once it has enough buffered video, the player can prepare the next three episodes and keep the previous one ready for a backward swipe. Halfway through an episode, the targets are the first 30%, 20% and 10% of the next three episodes. At 80% they rise to 50%, 40% and 30%. Actual coverage depends on bandwidth and source availability. Prefetch runs without starting another video decoder.

| What you see | What the player does |
| --- | --- |
| A premiere shows 360p | Some public videos only come in 360p. If a multi-quality source lacks 540p, the player prefers the closest lower resolution. If all options are higher, it picks the lowest one. |
| Playback stops while the buffer grows | The player tracks the playhead and buffer separately. It can reopen a stalled stream twice at the last position. Android can temporarily step down one level if video is missing or a second recovery is needed. |
| The player shows “Reloading” | An empty response triggers one automatic retry after **five seconds** by default. No error panel or countdown appears during recovery. A longer `Retry-After` takes precedence. For delays over two minutes, retry manually. Pause, change episodes or leave to cancel. |
| An episode is listed but has no stream | The publisher supplies the episode index and media separately. The player checks the episode identity before opening a source. Use **View episode on Hongguo** for the verified page. When the episode cannot be verified, the player offers the series page. Some titles require the Hongguo app. |

The bundled catalogs index [1,596 episodes across 20 live-action titles](assets/catalogs/hongguo.json) and [6,804 episodes across 20 animated titles](assets/catalogs/comic.json). Availability depends on the publisher. Native clients also list [public FlickReels editions](assets/publishers/flickreels.json) for *少夫人来自东北3* (episodes 1–12) and *十八岁太奶奶驾到，重整家族荣耀第五部* (episodes 1–19). Random Hongguo playback checks exclude these editions.

## Desktop and device handoff

<p align="center"><img src="docs/screenshots/windows-theater.webp" width="960" alt="Windows Theater with channel tabs, search and title cards"></p>

| Fullscreen playback on Windows | Episode side panel |
| :---: | :---: |
| <img src="docs/screenshots/windows-playback.webp" width="480" alt="Windows playback controls below a portrait video"> | <img src="docs/screenshots/windows-episodes.webp" width="480" alt="Episode list beside a video in the Windows player"> |

The player centers 9:16 dramas at their original aspect ratio and keeps controls close to the picture on wide displays. On phones, tablets and computers, tap or click midway up the left or right side to seek back or forward five seconds. Tap the center to play or pause. With a keyboard, `↑` and `↓` follow episode order even during the opening recommendation.

| Action | Shortcut |
| --- | --- |
| Play or pause | `Space` / `K` |
| Previous or next episode | `↑` / `↓` or `Page Up` / `Page Down` |
| Seek back or forward five seconds | `←` / `→` |
| Toggle fullscreen, episode picker or controls | `F`, `J`, `C` respectively |

- **Handoff.** Use Share to copy a link or display a QR code. The other device can scan, paste or use NFC on supported phones. It resolves the video independently. A link reveals the title and episode identifiers and your position, so share it only with people you trust.
- **Downloads and cache.** Saved files appear in Downloads after byte count and SHA-256 checks. Some encrypted files still need a network connection to obtain a license. Clear temporary data in **Settings → Storage**. Automatic cleanup runs every seven days for charts, episode lists and images. It keeps downloads, favorites and history.
- **Interface.** Follow the system language or choose Simplified Chinese, Traditional Chinese or English. Use bundled or system fonts, reduced motion, picture fit controls, picture-in-picture and imported timed comments. Titles and synopses retain the publisher’s wording.

## Install or build

Open **Settings → About Sableen** to see the installed version, release notes and licenses, or check GitHub for a stable update. A dot on Settings marks a new release. Select **Download update** to fetch and verify the package size and SHA-256. Select **Install update** to continue in the system installer. Version `1.0.7+1` predates the updater, so the first upgrade requires a manual download.

Download the package for your platform from [Releases](https://github.com/HyperionAura/Sableen/releases) and check it against `SHA256SUMS` from the same release. Successful builds on `main` publish automatically after verification. Tags include the Flutter build number, so `v1.0.7+1` and `v1.0.7+2` identify separate releases. [Release policy](docs/development.en.md#stable-releases)

| Platform | Installation |
| --- | --- |
| Android 7.0 or later | The universal APK supports ARM64, ARMv7 and x86-64. In-place updates require the same signing certificate. |
| HarmonyOS 5 and later | [Build the HAP](docs/development.en.md#harmonyos). The bundled ArkWeb player supports the Web media sources. Physical devices require signing. AppGallery updates depend on store availability. |
| Windows x64 | Run the installer and follow the prompts. |
| Ubuntu 24.04 x64 | Open the DEB with the system software installer. |
| macOS | When a notarized universal ZIP is available, unzip it and move the app to Applications. Supports Apple silicon and Intel. |
| Web | Serve the static files over HTTPS. Offline features require a service worker. |
| iOS | Optional jobs run simulator tests and produce unsigned builds. Sign the app before installing it on hardware. |

The Web app supports browser-compatible public media, an offline shell and explicit downloads. Some native on-demand sources are unavailable in browsers. Clearing site data also removes browser downloads. [Web deployment and browser tests](docs/development.en.md#web-deployment)

Building the ARM64 APK requires Flutter `3.50.2`, Dart `3.14.2`, Rust `1.99.1`, JDK 17 and the [Android toolchain](docs/development.en.md#android). Run the following commands from the repository root. Local builds use the debug certificate when `android/key.properties` is absent. An in-place update requires a matching certificate.

```sh
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

## Verification and feedback

On 2026-12-26 a PLK110 running Android 17 played a random later episode from each of two dramas and two animated series, excluding FlickReels. Profile tests checked episode identity, decoded dimensions and playhead progress. The `1.0.7+1` ARM64 release replayed the same four episodes at 540p, reaching 21–25 seconds. Separate checks covered two earlier failures in drama episode 26 and [animated episode 32](docs/screenshots/android-comic-playback.webp). [View all four device captures](docs/screenshots/android-540p-sample.webp)

The following measurements cover two builds from before adaptive buffering and silent retries. The development guide identifies each build by its APK digest.

- **Autoplay** — The first run captured a black frame followed by a different series. The cause remains unknown. A second five-minute run advanced from episode 26 to 29, resuming episodes 27 and 28 from saved positions. At 300 seconds the player showed episode 29 at 1:37. [Four episode captures](docs/screenshots/android-continuation.webp) · [Both runs](docs/development.en.md#continuous-playback-observations)
- **Swipes and memory** — The same phone handled 20 swipes in five rounds. Process PSS measured 247.7–250.6 MiB at the end of each round. A separate sampler running every three seconds recorded a high of 264.7 MiB. No video decoder remained active seven seconds after leaving the player. [Raw samples](docs/measurements/plk110-1.0.7-stress.csv) · [Chart and measurement method](docs/development.en.md#repeated-swipes-and-memory-reclamation)
- **Leaving and reopening** — After the Android teardown change, the same process ran six playback sessions. No video decoder remained active about a second after each exit. Android still logged graphics buffer release warnings. [Updated device captures](docs/screenshots/android-reopen.webp) · [Results and limitations](docs/development.en.md#leaving-and-reopening-the-player)

Run `flutter analyze --no-pub` for static checks and `flutter test --no-pub test` for quality selection, prefetch, retry and resume tests. Device tests verify website links, playback sessions, decoded dimensions, playhead movement and resource release separately. When reporting an interruption, include the device, OS, title, episode, resolution and timestamp. Hide notifications, QR codes and signed media URLs in screenshots and logs.

[Build and test commands](docs/development.en.md#local-builds) · [Android results](docs/development.en.md#android-prefetch-measurements) · [CI workflow](.github/workflows/stable.yml) · [Report an issue](https://github.com/HyperionAura/Sableen/issues)

## License

Sableen is an independent project with no affiliation, partnership or endorsement from Hongguo or its operator. The [project license](LICENSE) covers the repository code. Third-party content and trademarks belong to their respective owners. Their use is subject to applicable laws, platform terms and permissions.
