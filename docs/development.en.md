# Local builds, media integration and releases

[简体中文](development.md) · [Project overview](../README_EN.md)

## Local builds

CI pins Flutter `3.50.2`, Dart `3.14.2`, Rust `1.99.1` and flutter_rust_bridge `2.13.0`. The Rust `sableen-ci` tool checks versions, verifies packages, and publishes releases. The existing media maintenance scripts and their tests use Python 3.11 or later. Restore the Flutter and Cargokit dependencies from their lockfiles at the repository root. CI checks release version alignment across Flutter, Rust, the FFI plugin and Apple pods. The application build number comes from `pubspec.yaml`. [Toolchain setup](../.github/actions/setup/action.yml)

`sableen-ci` uses NextJSON for Flutter YAML, Cargo TOML, and HarmonyOS JSON5 configuration, as well as JSON in asset manifests, command output, and release workflows.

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

### In-app updates

After startup, the client checks [GitHub’s latest stable release](https://api.github.com/repos/HyperionAura/Sableen/releases/latest) in the background. Automatic checks run at most once every six hours per process. Manual checks can retry sooner. Errors preserve the last result and leave playback alone. Flutter supplies `FLUTTER_BUILD_NAME` and `FLUTTER_BUILD_NUMBER` at compile time. The comparison uses all four numbers, so `1.0.7+10` follows `1.0.7+9`.

The updater requires an exact platform filename, repository path and GitHub `sha256:` digest. Downloads go to separate directories in the application cache. Cancellation or verification failure removes the partial file. Opening the package triggers a second verification. Digests detect corruption. Publisher trust still depends on GitHub and platform signing. The following test downloads and checks the published Windows installer, then deletes it without launching it. The test uses environment variables such as `HTTPS_PROXY`. The application uses the system proxy.

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_GITHUB=true test/update_test.dart
```

- Android checks the package name, target version code and signing certificate. If prompted, allow installs from this source in Settings, return and select **Install update** again. A debug certificate cannot replace a release certificate. Uninstalling deletes application data.
- Windows and Ubuntu pass the verified EXE or DEB to the system. macOS reveals the notarized ZIP in Finder for extraction and replacement. iOS currently provides release information only.
- **Update and reload** checks the site's `version.json`. Deploy all files together and revalidate the entry point, scripts and version file. If the offline shell is active, the page waits for the new service worker to verify its assets and activate.

### HarmonyOS

`ohos` is a Stage project for phones and tablets. ArkWeb loads Flutter, Rust Wasm, fonts and catalogs directly from the HAP. Playback requires WebAssembly, service workers and supported media codecs. Native-only on-demand sources, NFC and camera scanning are unavailable in this target.

Install DevEco Studio, HarmonyOS SDK `26.0.1`, Python 3.11 or later, `flutter_rust_bridge_codegen 2.13.0`, `wasm-pack 0.15.1` and Rust `nightly-2026-11-08` with `rust-src`. Run the following from the repository root, with no other Flutter builds running in this checkout.

```powershell
python tool/build_harmony.py --studio 'D:\DevEco Studio'
```

The script checks `pubspec.yaml`, the Flutter output and `ohos/AppScope/app.json5` for version agreement. It runs Hvigor and verifies the HAP bundle name, build mode, version and each embedded Web file. Version codes use the Android numbering scheme. Use `--reuse-web` after ArkTS-only edits. For hardware testing and distribution, configure signing for `com.blue.sableen` in DevEco Studio. Keep signing material and local configuration out of Git.

The development emulator accepts unsigned HAPs. Start and unlock the emulator before running the following commands. If several devices are connected, add `-t` followed by the target identifier before `install` and `shell`.

```powershell
$hdc = 'D:\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc list targets -v
& $hdc install -r 'ohos/entry/build/default/outputs/default/entry-default-unsigned.hap'
& $hdc shell aa start -a EntryAbility -b com.blue.sableen
```

The app displays GitHub releases. **Check AppGallery** separately queries AppGallery Kit and requests the system update dialog when the store offers an upgrade. Publishing a GitHub release does not publish to AppGallery. The public `main` workflow excludes unsigned HAPs.

The HarmonyOS `7.0.0.130` phone emulator (720 × 1440) ran the unsigned `1.0.7+2` HAP. Checks covered cold start, public video playback, [returning to the theater](screenshots/harmonyos-theater.webp), the GitHub version check, licenses and opening the external browser. AppGallery Kit returned `resultCode=-1` and the app displayed the error. Installation on hardware and an AppGallery upgrade remain unverified.

### Windows x64

Install Visual Studio with the Desktop development with C++ workload and Inno Setup 6. The packaging script includes the application and runtime assets from `build/windows/x64/runner/Release`. Build from the repository root. Set `APP_VERSION` to the application version and `SABLEEN_VC_REDIST` to the x64 Visual C++ CRT directory containing `vcruntime140_1.dll`. Compile `tool/ci/windows.iss` with Inno Setup to produce `dist/Sableen-windows-x64-setup.exe`, or select an output directory using the compiler option. [Installer definition](../tool/ci/windows.iss) · [Runtime discovery and installation checks](../.github/workflows/stable.yml)

```powershell
flutter build windows --release --no-pub
```

Windows debug and release builds in one checkout share `windows/flutter/ephemeral`. Run debug integration tests and release builds sequentially. Before packaging, compare the SHA-256 of `Release/flutter_windows.dll` with `bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll` in the active Flutter SDK.

In debug mode, `media_kit` 1.2.6 stores a native pointer for Dart hot restarts in a temporary file keyed by process ID. Windows can reuse a process ID after exit. The debug runner removes the matching file at process startup and on normal exit so a new process cannot load a stale pointer. Hot restarts within that process retain the record. [Windows runner](../windows/runner/main.cpp)

### Android

Install JDK 17, Android SDK Platform 36, CMake 3.22.1, the project’s NDK and Platform Tools. These commands produce a universal ARM64, ARMv7 and x86-64 APK and update an ADB-authorized device. An in-place update requires the same signing certificate as the installed copy. With multiple devices connected, select the target using the ADB `-s` option. When `android/key.properties` is absent, Gradle signs the release-mode APK with the local debug certificate. [Signing configuration](../android/app/build.gradle.kts)

```sh
flutter build apk --release
cargo +1.99.1 run --locked --manifest-path tool/ci-rs/Cargo.toml -- verify-assets build/app/outputs/flutter-apk/app-release.apk
adb devices -l
adb install -r build/app/outputs/flutter-apk/app-release.apk
adb shell am start -W -n com.blue.sableen/.MainActivity
```

To build only for ARM64, run `flutter build apk --release --target-platform android-arm64`. The default output is `build/app/outputs/flutter-apk/app-release.apk`. For single-platform builds, Gradle filters native dependencies such as the media player to avoid advertising architectures that lack Flutter and Rust libraries. Starting with `1.0.6+1`, the Android package derives its base `versionCode` from the release version and build number (`1.0.6+1` maps to `1000601` and `1.0.7+1` to `1000701`). It can replace older packages signed with the same certificate. Flutter adds its ABI offsets when `--split-per-abi` is used. For an APK, `verify-assets` expects all three architectures in the universal build.

After a cold start, `sableen-ci android-catalog` checks the selected chip and visible cards in For You and both Hongguo channels. Once the publisher audit passes, CI runs `android-offline` on a dedicated emulator. The test locates each title by name and downloads the selected episode. It disconnects the emulator, restarts the app and opens the same episode from Downloads. It checks for the absence of a default network before and after playback.

Android CI builds the integration test APK and the universal distribution APK before starting the emulator. Ubuntu installs `libpulse0` explicitly and checks QEMU with `ldd` before launch. Both emulator logs from run 61 showed QEMU exiting before boot because `libpulse.so.0` was missing. The first attempt uses an API 35 Google APIs image with KVM and Xvfb/Mesa. The fallback uses a fresh API 34 AOSP image, a separate ADB port, and headless SwiftShader. It retries display setup failures, boot failures and recognized test transport failures. Assertion failures fail the job. Each attempt uploads its own available diagnostics. [Workflow](../.github/workflows/stable.yml) · [Android checks](../tool/ci/android-smoke.sh)

On Android, background SHA-256 verification of a FlickReels download also records MPEG-TS video access points and timestamps. Opening the verified episode creates a local HLS byte-range playlist that references only the adjacent `.ts` file. This lets the decoder start at the preceding keyframe when resuming or seeking, without transcoding or copying the media. Removing the download also removes the playlist. [Download queue](../lib/download_queue.dart) · [Local HLS index](../lib/offline_hls.dart)

The local playlists for the first episodes of *少夫人来自东北3* and *十八岁太奶奶驾到，重整家族荣耀第五部* measured 2,179 and 1,941 bytes respectively. Both preserved the audio and video stream hashes, packet sizes and timestamps. Using FFmpeg `-copyts` to retain source timestamps, the check sampled 11 positions per episode, including 42 ms, 5.282 seconds and both sides of the 10-second segment boundary. Three consecutive frames at each position matched the corresponding sequential decode after scaling to 96×168.

The test compares online and offline playback with publisher reference frames. For FlickReels HLS, it checks the byte count and SHA-256 of the concatenated segments against the catalog before extracting the reference frames. During offline playback it also pauses, rewinds to the start, resumes and checks for two distinct frames again. [Android checks](../tool/ci/android-smoke.sh) · [Offline playback verification](../tool/ci-rs/src/android/media.rs)

On an Android 17 x86-64 emulator, the universal APK (SHA-256 prefix `6f591c6ca2cbbc32`) played episode 1 of *少夫人来自东北3* after an offline cold start. After a paused seek to 1:29, screenshots matched the source at 89.0 and 95.0 seconds. After exiting and cold-starting offline again, screenshots matched 101.6 and 113.6 seconds. Both runs resumed after rewinding to the start and held no active decoder seven seconds after leaving the player.

To check the short drama channel alone, launch a fresh installation on a dedicated emulator. With `adb`, `curl`, `ffmpeg` and `ffprobe` on `PATH`, run `cargo run --locked --manifest-path tool/ci-rs/Cargo.toml --features android-offline -- android-offline hongguo`. Use `comic` for the animation channel or omit the channel name to check both. The first title in each selected catalog must have a verified, downloadable full episode. The check temporarily disables Wi-Fi and mobile data on the emulator.

## Home recommendations

For You, both Hongguo channels and startup share local favorites and up to 512 episode records. Actual watch time and watch fraction feed two interest windows with four-day and 35-day half-lives. Evidence grows logarithmically within each series. A deliberate upward swipe after 0.3–4.5 seconds of decoded premiere playback adds a local skip. The ranker applies a small genre penalty after distinct series in that genre are skipped. Up to 128 skips contribute for 14 days.

For You targets **80% animated series and 20% live-action dramas**. Each series contributes its highest-scoring season from its best source tier. Within a tier, each group of five puts a drama between two pairs of animated series. If the tier cannot supply one complete group, all its candidates remain visible. Web lists titles with usable files first. Both dedicated channels retain every season. Search, favorites, startup autoplay and end-of-series recommendations work independently.

The local date seeds exploration. Dart looks up chart positions directly and computes affinity once per candidate. With no positive viewing signals the ranker skips document frequencies. Otherwise it counts only matching genres and title bigrams. It chooses from the next 32 candidates in the relevant queue, penalizing genre and title overlap with the four most recent picks. The rolling window only computes new comparisons. Returning to Theater preserves order and scroll position until a manual refresh or the next day. [Recommendation ranking](../lib/recommendation_rank.dart) · [Viewing signals](../lib/viewing_interests.dart)

With bounded title and tag lengths, sorting and reranking `n` scored candidates take `O(n log n)` time and `O(n)` auxiliary space. The ranker never builds a pairwise similarity matrix. In the Windows integration test, the bundled catalog with no history produced 16 animated series and four live-action dramas on the initial draw and each of nine refreshes. The test checks every group and verifies that title IDs are unique.

After the last episode, playback checks for the next season’s premiere. Bundled records carry series identifiers. Online records can match on the complete normalized title and consecutive season numbers. Native clients can look up the full title and load the next season’s episodes on demand. Reopening a completed finale also checks for the following season. After the series ends, autoplay samples similar titles by genre and title overlap, recycling older selections once the related pool is exhausted. A published gap within a season leaves the episode picker available. [Season identity](../lib/season_identity.dart) · [Related titles](../lib/related_titles.dart)

The player reopens a source after 16 seconds without network progress or eight seconds of decoder stall. Even if the buffer keeps growing, a stationary playhead triggers recovery after 30 seconds. Native clients check mpv while the playhead is stationary and can recover earlier after two consecutive idle samples. Transient open errors, interruptions and stalls share two retries, delayed by one and two seconds. Recovery retains the episode, position and playback rate. Source cooldowns have one separate retry. Both allowances reset after 20 seconds of steady playback. Leaving, pausing, changing episodes or backgrounding the player cancels a scheduled retry. [Player recovery](../lib/playback.dart) · [Stall detection](../lib/playback_stall.dart)

If a direct Hongguo website MP4 fails, the native client can check its current size and open a local session that validates byte ranges for the same URL. A failed prefetched session is released before trying direct playback. On Android, audio without video or a second recovery attempt can temporarily select the next lower rendition offered for this episode. The preference for later episodes stays unchanged. [Native open](../lib/player_open_native.dart) · [Rendition selection](../lib/playback_source.dart)

On Windows, the following live regression opens each season finale of *纨绔世子，我的目标是娶公主* and seeks to three seconds before the end. It waits for the player’s completion event and checks decoding and playback speed on the season-two premiere and the subsequent recommended title. The test needs an available index and media origin.

```powershell
flutter test -d windows --dart-define=SABLEEN_VERIFY_LIVE_SEASONS=true '--name=Live Hongguo index resolves consecutive seasons' integration_test/playback_test.dart
```

## Startup recommendations and playback handoff

A cold launch opens a playback loading screen. A valid handoff opens its episode at the shared position. Startup and the play-recommendations button make a fresh weighted draw from published premieres, with one entry per series. Verified full episodes and official Hongguo videos are in the first group. Verified full episodes receive extra weight. Watch time, favorites, genre and chart rank influence the draw. Recent exposure reduces weight, and another candidate in the same group takes precedence over the previous lead. [Startup selection](../lib/startup_recommendations.dart)

**Settings → Storage → Clear cache** clears reconstructible chart, episode-list and image data. The app checks the seven-day interval at startup, on foreground entry and during extended use. Favorites and viewing history keep the title metadata they need, and the download manager retains verified files. [Cache maintenance](../lib/library.dart)

Swipe up or use the switch-title button during loading or in the first ten seconds of a full episode to open another title. The recommendation pass groups seasons of the same series, then returns to normal episode navigation when the pass ends. Stay to continue in release order. Startup autoplay is muted in browsers. If the browser blocks a later audible start, playback retries muted and offers an unmute control. Titles with only public previews play the available clip.

Use the share icon on the player to show a QR code or copy a resume link. Switch to Receive in the panel or open handoff from the catalog to scan, enter, or paste a link. The QR code and link carry a versioned record with the exact edition, episode, playback position and duration. The receiver validates the record and resolves the episode from its own sources. An unavailable episode leaves the current session open.

| Platform | Receiving and sharing |
| --- | --- |
| Android | Camera scanning and NFC reception are available on supported devices. Sending over NFC requires HCE. Start NFC on each device and bring their backs together. |
| iOS | Scan a QR code or receive from an Android sender using Core NFC. Share from iPhone using a QR code or link. The iOS provisioning profile needs the Runner's TAG reader entitlement. |
| macOS and Web | Scan with a camera and permission. Browser scanning requires HTTPS or a loopback address. Web-generated resume links can also open directly in the browser. |
| Windows and Linux | Display a QR code or paste a resume link. |

NFC offers the record while the sending sheet is open and the app is in the foreground. To verify proximity handoff, use an Android device with HCE and test with both Android and iPhone receivers. Check the episode and playhead on both devices. Repeat with a QR code and with an edition unavailable on the receiver. [Handoff record](../lib/playback_handoff.dart) · [Android NFC channel](../android/app/src/main/kotlin/com/blue/sableen/NfcHandoffChannel.kt) · [iOS Core NFC](../ios/Runner/HandoffNFC.swift)

The integration tests use public full episodes from the publisher to verify episode and playhead restoration, a startup swipe, and automatic episode advance. For native HLS, the player waits for the playhead to advance before seeking to the shared position. [Integration tests](../integration_test/playback_test.dart)

```powershell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_PUBLISHER_STREAM=true --name 'A playback handoff opens|Startup recommendations swipe' integration_test/playback_test.dart
```

## Search and playback layout

The capsule bar opens Favorites. Downloads opens from the catalog header and the grid layout remains available in Settings. Reselecting Theater scrolls to the top, and reselecting it at the top refreshes the catalog. Pull-to-refresh uses the same request. The capsule highlight follows a spring and the refresh indicator morphs between Material 3 shapes. The catalog background and video texture are isolated from these animated layers. System reduced motion stops the morph and settles navigation immediately.

Long press, right click or use Shift+Enter on a focused title card to open its synopsis and tags. Bundled synopses come from the publisher detail page and match by series ID. Regenerate them with `python tool/refresh_catalogs.py --synopses`. For online titles the app reuses known metadata or performs one deduplicated lookup. [Card details](../lib/drama_details.dart) · [Publisher metadata](../assets/publishers/hongguo-synopses.json)

Search shows local matches first. Ranking considers title prefixes, substrings, term order, genres and synopses, with character-bigram similarity for minor typos. After a 260 ms pause the native client queries the Hongguo App keyword API through the same anonymous installation used for playback. Requests reuse the 7.2.2.32 signer, accept only branch-0 digests, and merge at most three cursor pages. The website index is used when the App request fails or returns an empty page. If it also fails, local results remain; a successful empty App answer does not raise a network warning. Results share the same catalog, episode lookup and playback path as chart entries. [Ranking](../lib/search.dart) · [App search](../rust/src/hongguo/search.rs) · [Website fallback](../rust/src/api/discovery.rs)

Concurrent searches for the same term share one request. Episode lists and cast lookups use the same approach per title. The cache holds up to 20 queries and their result IDs for 60 seconds and resets on chart refresh. The catalog normally keeps 384 recent search-only titles, retaining the current response, chart entries, favorites, history and loaded series separately. Charts load at cold start, on a top-of-catalog Theater reselect or after a pull-to-refresh. Ordinary tab switches and returning from the player keep the active feed. Covers require public HTTPS URLs. Trusted `novel-pic` images use 640-pixel-wide JPEG variants.

Native App search, episode lookup and playback share one guest installation. Concurrent first requests wait for the same registration. The client attempts to save the profile before sending the search, detail or playback request and can reuse the profile in memory if storage fails. Registration already in progress can finish and serve later requests if a search or playback lookup times out. A reset discards obsolete registration responses, and the next initialization repairs damaged stored profiles. System proxy lookups share work only for identical URIs in flight. The fixed API origin reuses up to four clients for 30 seconds, keyed by proxy and response size limit. Each client caches up to three idle HTTP/1.1 connections per host. Proxies with credentials bypass this cache. [Guest session](../lib/hongguo_session.dart) · [Network configuration](../rust/src/http.rs)

Cards prompt viewers to open a title to load its episodes when native episode lookup is available. The card shows loading in place and updates when the episode list arrives. Cards and the episode picker display source status for full episodes, on-demand streams and public previews.

`TheaterMotion` defines the Material 3 Expressive springs, panel transitions and poster path. Filled, outlined, elevated and icon buttons opt into Expressive shape and state transitions; returning to the Theater tab scrolls to the top with an emphasized decelerate curve. One animation drives the header, controls and scrim. Episode swipes settle from their release position and velocity. With reduced motion, controls and panels switch immediately, swipes still change episodes, and a static icon indicates loading. Flutter composites the poster flight and keeps the video texture mounted. [Motion parameters](../lib/theater_motion.dart) · [Episode swipes](../lib/episode_swipe.dart)

The player centers 9:16 dramas within the available width and height and keeps controls close to the picture on wide screens. Tap the left or right side at mid-height to seek back or forward five seconds. Tap the center or press Space to play or pause. Left and Right move five seconds per press. Rapid repeats share a pending seek target. Up and Down follow episode order, while a swipe up during the opening recommendation still switches titles. [Keyboard and tap controls](../lib/playback_shortcuts.dart)

Tap above or below the seek zones or press `C` to toggle the controls. They hide after three idle seconds during playback, and buffering and playback events do not restart the timer. Controls stay up while playback is paused, the timeline is being dragged, or a panel is open. The More menu and accessibility actions can hide them on demand. Autoplay keeps the controls hidden and waits for an open panel to close before advancing. [Playback state](../lib/playback.dart) · [Player controls](../lib/playback_chrome.dart)

Hongguo on-demand playback on Android handsets requests `mediacodec` decoding and direct `mediacodec_embed` output. During a quality change, the player sizes the video surface for the selected rendition before opening it at the current position. This prevents a first-frame resize from resetting the playhead. If audio advances without video dimensions, recovery can switch to GPU output within the existing retry budget. [Video surface](../lib/playback_window.dart) · [Stream switching](../lib/playback.dart)

On Android, `media_kit_video` 2.0.1 replaces the JNI global reference to a `Surface` on resize and deduplicates cleanup by numeric handle. Android can reuse a released handle. The Gradle build retires the previous reference after the plugin’s five-second delay, removes stale entries for newly allocated handles and clears the active handle on cleanup. On Windows the plugin replies to `Dispose` after unregistering the Flutter texture and freeing the mpv render context. It synchronizes resizing with raster reads and cleans up outputs that have no registered texture after device loss. Both builds patch local copies. After a plugin upgrade, retest paused quality changes, repeated player entry and exit, and window closure. [Gradle](../android/build.gradle.kts) · [Disposal backport](https://github.com/media-kit/media-kit/pull/1474) · [Texture backport](https://github.com/media-kit/media-kit/pull/1468)

On Android 12 and later, the target cadence is the video frame rate multiplied by playback speed. Eligible seamless display modes retain the resolution and start at 60 Hz. The app clears the request on pause or when leaving the foreground. Android selects the final mode. [Android display mode handling](../android/app/src/main/kotlin/com/blue/sableen/MainActivity.kt)

Compact portrait layouts place the title, episode picker and timeline in the bottom safe area. Side actions have 48 dp targets with 12 dp gaps and move into the footer when height is limited. The landscape shortcut follows the bottom edge of the video. It waits for system rotation and falls back to local rotation if the window stays in portrait. The episode picker opens in a side panel in landscape when the usable area is at least 840 dp wide and 480 dp high. A reported hinge or half-open fold keeps the player and panels within one continuous display area. [Viewport](../lib/playback_window.dart) · [Player panels](../lib/player_sheet.dart)

On mobile, Permissions and Features opens the OS app settings. Android devices with picture-in-picture support can also toggle the player shortcut and manage system authorization from that page. The system authorization status refreshes on return. [Permission settings](../lib/device_access_settings.dart)

Routine episode and quality changes reuse the player and video widget. Libmpv disk caching is off. When size and duration are known, mobile clients budget 24 seconds at the average bitrate plus 50% headroom, round up to whole MiB and clamp the result to 3–8 MiB. Missing metadata and automatic recovery use 8 MiB. The back buffer holds up to 0.5 MiB. Desktop limits remain 16 MiB forward and 2 MiB back. These limits cover the demuxer. Process PSS also includes decoded frames, textures and platform resources. [Buffer limits](../lib/player_open.dart)

The bundled Hongguo catalog reuses the release ID list. Actual files and previews are stored by position. Other episodes are created on demand, with at most eight temporary episode objects cached per season. On Windows, 50 of the 8,400 bundled positions had stored file metadata. An aligned list supports adjacent steps in `O(1)` time. Gaps and mismatches trigger an ID lookup to preserve release order. Resume indexes only the matching history records and takes `O(history length + episode count)` time in the worst case. [Episode lookup](../lib/episode_media.dart)

Flutter’s image cache holds up to 24 entries and 6 MiB on mobile and 64 entries and 16 MiB on desktop. Poster decode sizes use the display width and a pixel ratio capped at 2.5. Under memory pressure the app stops prefetching and releases unused images, cast, search and season caches while keeping playback, favorites and progress intact. The comment overlay reuses up to 64 text layouts and interpolates media time for up to 400 ms. Scrolling stops on pause, buffering and reduced motion. [Comment overlays](../lib/danmaku.dart)

The [prefetch queue](../lib/playback_prefetch.dart) follows autoplay across episodes, seasons and related titles. At 50% of the current full episode, it targets the first 30%, 20% and 10% of the next three episodes by duration. At 80% it extends those prefixes to 50%, 40% and 30%. The queue can run one source lookup alongside one batch of media requests. After each batch it checks playback progress and prioritizes missing data for the nearest episode. Playback takes ownership of the prepared session and keeps subsequent entries in order. If a source lookup is still pending, playback waits up to two seconds before opening the episode normally.

After 700 ms of the intro or one second of regular playback, the player can warm the next title or episode when about five seconds are buffered. With about eight seconds buffered, it can warm the next three positions. For 15 seconds after an underrun, those thresholds rise to nine and twelve seconds. Eligible sessions stay ready for a backward swipe and are released as they leave the window. Native warmup starts with one 256 KiB MP4 block or one HLS segment up to 4 MiB after source lookup and indexing. Native clients get the current size of a public MP4 from the origin and reuse its range session. Manual swipes wait at most 180 ms for a pending lookup. [Native prefetch](../lib/playback_prefetch_native.dart)

Swipes preview the destination and check the series and episode IDs on release in case the recommendation window ended during the gesture. A swipe during initial loading, an episode change or an automatic retry stops waiting for the previous lookup. After a finale, viewers can swipe to another episode as soon as the player selects the next title, even while its premiere is loading. The player releases late sessions and skips history entries for episodes that never played. Episode changes display the available poster immediately. The loading indicator appears after 200 ms. When resuming, the player shows the saved position first. Once the duration is known, the timeline enables seeking and shows the buffered range. [Playback feedback](../lib/playback_feedback.dart)

Opening a title uses its available episode list immediately. Official Hongguo MP4s from the catalog open directly and the timeline uses the decoded duration. Videos substantially shorter than the published episode are labeled as previews. The player restores progress for a matching cut and preserves longer-cut progress when playing a preview. When an episode lookup is needed, the playback page shows progress and Back cancels the open. The watchdog waits 16 seconds for network progress and 8 seconds for a stalled decoder. Transient failures can reopen at the saved position up to twice. [Player](../lib/playback.dart) · [Stall detection](../lib/playback_stall.dart)

Native playback starts with the first frame and rebuilds roughly two seconds of buffer after an underrun. The prefetch queue requests another batch when the current episode has five seconds buffered at the current speed or the buffer reaches the end. Pausing, seeking and buffering suspend new requests. Pending sessions expire after five minutes. Backgrounding, changing quality, exiting and memory pressure release pending sessions.

The [MP4 index](../rust/media-core/src/mp4.rs) maps audio and video sample times to file offsets. Native clients store 256 KiB blocks in anonymous temporary files and keep encrypted media encrypted. Publisher HLS uses complete segments based on cumulative `EXTINF` durations. The local server reads cached segments and streams the rest on demand. Each native episode has a 64 MiB temporary storage limit. Web clients use up to 32 MiB of Blob data per MP4 when CORS exposes byte ranges. The page’s service worker reads the remaining range. Cache misses and preparation failures fall back to ordinary playback. [Native implementation](../lib/playback_prefetch_native.dart) · [Web implementation](../lib/playback_prefetch_web.dart)

Native remote MP4 and CENC playback uses 256 KiB block boundaries. Foreground reads and prefetch share eight Range lanes per media session. Single-block reads run directly. Longer requests deliver bytes in file order as soon as the first block is ready. Each lane hands off its block before fetching another, so a slow player limits read-ahead. Initial warmup fetches one block. Later batches fetch up to eight and commit them to the temporary file in order. [Native range reader](../rust/src/cenc/source.rs)

Each foreground response has up to eight blocks in flight or awaiting delivery and one being written, at most 2.25 MiB of payload. The session cache normally holds up to four blocks, rising to eight during prefetch. Committed blocks leave the cache. Thread stacks, transport buffers, file indexes and decoders use additional memory.

Rust takes ownership of exclusive full HTTP blocks, processes CENC in place and writes the same buffer to the loopback socket. Shared ciphertext cache hits need a private writable copy. File reads reuse one scratch buffer. HTTP assembly, the network stack and the decoder can still copy data. Run `cargo test --locked --manifest-path rust/Cargo.toml foreground_and_prefetch -- --nocapture` to exercise a local origin that withholds responses until eight distinct ranges arrive. The test also checks an unaligned start, ordered delivery across batches and a short final block.

Five independent runs of the Rust debug test on Windows x64 delivered 2,097,142 bytes in order over loopback. The median was 9.97 ms, with a range of 8.78–40.65 ms. The largest peak working set from `GetProcessMemoryInfo` was 15.75 MiB for the test process, including the local origin, foreground reader and prefetch test. Timing starts at `Source::stream` and ends after checking the final block. Internet throughput, device decoding and time to first frame require separate measurements.

When the viewer swipes rapidly, cancelled synchronous requests can still be waiting for a response. Each player allows at most two outstanding speculative lookups and two outstanding write batches, including retired operations. Foreground opens run independently. Closing a session stops further commits. The local HLS server checks the loopback host, port and random session path and rejects requests with query parameters.

The playback cache accounts for allocated response capacity, with a 2 MiB total budget and a 256 KiB limit per entry. Larger valid responses still work for the current open. Readers share the cached response, which is zeroed when its last reference drops. Only the series page retains the episode index. An episode page validates the complete index and keeps its own binding. Eviction updates both the catalog and the download list, preserving bundled editions and earlier downloadable cuts.

An established MP4 session can retry the same range at the original URL after a dropped connection, HTTP 302, 408, 500, 502, 503, 504 or a truncated body. These failures share two retries per range with delays of 150 ms and 450 ms. The reader skips a retry if the delay would bring elapsed time to four seconds or more. Same-host requests preserve `If-Match`; cross-CDN redirects omit that header on the new host. Every response still checks the range, encoding, length and any existing strong ETag. Initial probes, access denials, `Retry-After`, version changes and oversized bodies skip these retries. [Range retries](../rust/src/http.rs) · [Response checks](../rust/src/cenc/source.rs)

On a cold start, native FlickReels playback reuses the validated playlist through a loopback `stream.m3u8`. The server streams segments on demand, avoiding a second remote playlist request and a temporary directory. A prefetched session serves `index.m3u8` with access to saved segments. The loopback port and upstream connections close when the session leaves the buffer window or the player exits. Automatic recovery can resolve and open the remote playlist directly.

Set `SABLEEN_VERIFY_PUBLIC_RANGES=true` to test one public preview from each catalog, covering decoding, pause, seek, completion, download and local playback. `SABLEEN_VERIFY_PUBLISHER_STREAM=true` also checks public FlickReels episodes, autoplay, handoff and recommendations. The offline playback check limits the decoder to local files.

`SABLEEN_VERIFY_RANDOM_HONGGUO=true` draws three Hongguo dramas and three Hongguo comics on each run. It checks video output through startup autoplay and catalog-card selection. A full episode must play past twelve seconds. Use `windows` or an Android device ID in place of `DEVICE`.

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO=true --name 'Random Hongguo' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_CHARTS=true` randomly selects one drama and one comic from the live Hongguo charts, excluding titles with bundled sources. It exercises episode lookup, website source validation and decoding. Both premieres must match the published running time and reach 12 seconds of playback.

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_CHARTS=true --name 'Random Hongguo online chart premieres decode' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_PAGES=true` draws a random title from each Hongguo channel and checks the website link for either episode 2 or 3 at random. The logs report the page match and public MP4 availability separately. Link verification does not count as successful playback.

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_PAGES=true --name 'Random Hongguo official episode pages' integration_test/playback_test.dart
```

`SABLEEN_VERIFY_RANDOM_HONGGUO_EPISODES=true` draws two titles per channel and selects a random later episode requiring Hongguo App lookup from each. The test requires configured video output, no active buffering and at least 12 seconds of playback. It reports failed decodes together at the end of each channel. Logs include titles, episode numbers, publication IDs, playback metrics and error categories, omitting media URLs and guest data.

Run the chart premieres, official pages, later episodes and rapid swipes together on an Android device with a profile build. Bundled samples exclude the catalog and edition IDs of FlickReels titles. The swipe check sends a Flutter memory pressure notification and verifies that the previous session closes while the current video keeps playing.

```sh
flutter drive --profile --keep-app-running -d DEVICE --driver=test_driver/playback.dart --target=integration_test/playback_test.dart --dart-define=SABLEEN_HONGGUO_DEVICE_SUITE=true
```

```shell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_RANDOM_HONGGUO_EPISODES=true --name 'Random Hongguo .* later episodes decode' integration_test/playback_test.dart
```

In `attempts`, `empty playback response` identifies an empty lookup response and `HTTP 429` identifies explicit rate limiting. A remaining wait without a cause indicates a local cooldown check. Offline fault tests use `SABLEEN_CENC_TEST_FILE` and a loopback HTTP server to cover HTTP 502, an unresponsive origin and decoding after recovery. A separate simulated cooldown checks cancellation on episode change and retry exhaustion.

`SABLEEN_VERIFY_FAST_HONGGUO_SWIPE=true` draws live official sources from both Hongguo channels, swipes forward three times, then swipes back and forward again. It records the time to playback and prefetch hits, checks reuse between adjacent positions, and confirms eviction outside the window and on exit.

`SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true` follows each contiguous run of public episodes in release order, starting with episode one. It plays at least 3.2 seconds, seeks to four seconds before the end, then lets the player advance automatically. Every 80 ms after the previous completion event, it checks the new playhead, duration, buffering state and video output. It records the first matching sample as `advanceMs`. Each title reuses one `Player`. After exit, the test checks completion history and manifest port closure for every episode. This test skips the middle of each episode.

```sh
flutter drive --profile --driver=test_driver/playback.dart --target=integration_test/playback_test.dart -d DEVICE --dart-define=SABLEEN_VERIFY_PLAYBACK=false --dart-define=SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true
```

For a full-length soak test, also set `SABLEEN_PUBLISHER_EDITION` and `SABLEEN_PUBLISHER_FULL_RUN=true`. The selected edition must include every published episode in order and contain at least 80 episodes. The test waits for each natural completion and checks player reuse, completion history, at least 90% watch time per episode, and port closure. Set `SABLEEN_PLAYBACK_TIMEOUT_MINUTES` in the driver's environment above the title's total runtime. Android CI runs 101 episode entries with a local CENC fixture. It uses player events to capture the advancing playhead and active video output for each episode, then checks playback order, completion and resource cleanup.

Set `SABLEEN_CENC_EPISODES=101` with `SABLEEN_CENC_TEST_FILE` to play the one-second repository fixture as 101 separate episodes. If `SABLEEN_CENC_SERIES` is set, the autoplay check uses `1.mp4` through `101.mp4` in that directory, each two seconds long at 720×1280. Set `SABLEEN_PORTRAIT_720` and `SABLEEN_PORTRAIT_360` to 25-second 720×1280 and 360×640 clips. All CENC fixtures use the repository fixture KID and key. These checks log time to both playback progress and configured video output, decoder and process RSS. They verify shortcuts, quality switches, resume and session cleanup. Inputs accept device file paths or loopback HTTP URLs forwarded with ADB reverse. Remote fixtures are copied to temporary device storage before timing starts. Fixture autoplay checks player behavior. Online availability depends on the publisher.

Run `dart tool/ci/portrait_fixtures.dart` from the project root. This host tool uses FFmpeg with libx264 and AAC to generate a distinct hue and audio tone for each episode. Set `SABLEEN_FFMPEG` to override the executable path. In another terminal, substitute the phone serial from `adb devices` for `DEVICE`. Remove the reverse mapping after the run and stop the fixture server with Ctrl+C.

```sh
adb -s DEVICE reverse tcp:37846 tcp:37846
flutter drive --profile --driver=test_driver/playback.dart --target=integration_test/playback_test.dart -d DEVICE --dart-define=SABLEEN_VERIFY_PLAYBACK=false --dart-define=SABLEEN_PORTRAIT_720=http://127.0.0.1:37846/portrait.mp4 --dart-define=SABLEEN_PORTRAIT_360=http://127.0.0.1:37846/portrait-low.mp4 --dart-define=SABLEEN_CENC_EPISODES=101 --dart-define=SABLEEN_CENC_SERIES=http://127.0.0.1:37846/series
adb -s DEVICE reverse --remove tcp:37846
```

With `SABLEEN_VERIFY_PREFETCH` enabled, the `Hongguo reuses` integration test checks warmup, autoplay, manual swiping and session cleanup under memory pressure. Timing starts at the previous episode’s completion event or gesture release. It ends when the target session has a positive video width and playhead position and has finished buffering. The test samples every 80 ms, so results include sampling delay.

In two Windows x64 debug runs of *搭讪之王*, autoplay to episode 2 took 324 ms and 524 ms. Swiping to episode 3 took 398 ms and 494 ms, respectively. Both transitions reused prefetched sessions with `d3d11va-copy` decoding. These timings apply only to these two desktop runs.

### Android prefetch measurements

#### 1.0.7 ARM64 release on hardware

On 2026-12-26 a PLK110 (Android 17, ARM64) received an in-place update to `1.0.7+1`, Android version code `1000701`. The local release used R8 and the debug signing certificate. The screenshots, swipe measurements and continuous playback observations below come from the build before the decoder teardown change. The installed `base.apk` and that package both had SHA-256 `5d29443b2793e334404d533e9633f1c07238aa0c3f623d46b8e6a8af80062817`. Checks covered the signature, 47 assets, 16 KiB alignment of ten ARM64 libraries and the Flutter and Rust executable segments. The device itself uses 4 KiB pages.

Episode 26 of *诚信第一，我在都市找老赖们收债* showed [two seconds left before retry](screenshots/android-retry.webp). Playback recovered automatically and reached [0:19 of 2:09 at 540p](screenshots/android-playback.webp). The [quality picker](screenshots/android-quality.webp) offered five resolutions. After a manual switch to 720p the episode reached 0:45. A swipe to episode 27 and a swipe back to episode 26 both kept 720×1280. On return to Theater, Continue watching showed 1:20. Reopening the player restored the 540×960 default and playback advanced to 1:25 and 1:33. Dimensions come from the app process’s decoder configuration in `dumpsys media.resource_manager`.

Opening episode 32 of *和离后我带女儿横扫魔域* from the [episode picker](screenshots/android-episodes.webp) showed the playhead at 0:01, 0:09 and [0:24 of 0:53](screenshots/android-comic-playback.webp). All three decoder samples reported 960×540. The first visit had already advanced to episode 33 by the time of capture, so those images were excluded from the episode 32 results.

The release build reopened the same four episodes using title IDs, episode IDs and measured durations from the profile run below. The screenshots follow the table order from left to right. Playhead readings were 0:06 → 0:22, 0:09 → 0:25, 0:05 → 0:21 and 0:09 → 0:24. Across these eight readings the process used 249.2–254.0 MiB PSS and had one HEVC hardware decoder each time. Both runs used the same sample.

![Two dramas and two animated series at 540p on the PLK110, showing episodes 32, 13, 35 and 208](screenshots/android-540p-sample.webp)

#### Repeated swipes and memory reclamation

Starting at episode 26, the same process handled five rounds of two upward and two downward swipes. Each round ended with a wait of about six seconds before checking the episode number and playhead. A separate process sampled every three seconds. Of the [49 samples in the CSV](measurements/plk110-1.0.7-stress.csv), 39 showed one active video decoder, ten showed none and none showed two concurrent decoders. With a decoder active, median process PSS was 249.8 MiB and the highest reading was 264.7 MiB. The table uses separate readings taken at the indicated checkpoints.

| Episode 26 checkpoint | Playhead | Process PSS | Active video decoders |
| --- | --- | ---: | ---: |
| Before swiping | 0:10 | 250.0 MiB | 1 |
| End of rounds 1–5 | 0:21, 0:32, 0:42, 0:52, 1:01 | 249.9, 247.7, 248.6, 248.2, 250.6 MiB | 1 each |
| Before memory pressure notification | 1:13 | 251.5 MiB | 1 |
| About 10 seconds after notification | 1:26 | 250.6 MiB | 1 |
| 7 and 22 seconds after returning to Theater | Closed | 243.5, 242.5 MiB | 0 both times |

![PSS and active video decoder count sampled every three seconds across 20 swipes. The blue line peaks at 264.7 MiB. Green marks one decoder and gray marks zero.](measurements/plk110-1.0.7-stress.svg)

The release test used `adb -s DEVICE shell am send-trim-memory com.blue.sableen RUNNING_CRITICAL` and checked whether playback continued. The profile test below separately verifies that the Flutter callback releases prefetched sessions.

#### Continuous playback observations

A cold start opened episode 26 of *诚信第一，我在都市找老赖们收债* without seeking. Captures showed 0:07, 0:23, 0:46, 1:11, 1:36 and 1:59, followed by episode 27 at 0:39 and 1:00. Episode 27 already had saved progress. The capture at 191 seconds was black and subsequent captures showed a different series. The cause of the change remains unknown. This run does not establish five minutes of continuous playback of the same series. The [64 samples](measurements/plk110-1.0.7-5min.csv) were taken every five seconds starting after player launch. The first 34 showed 540×960 HEVC, followed by 640×360 AVC and landscape HEVC. At 22 seconds after leaving the player, process PSS was 223.1 MiB with no active video decoder.

A second run opened episode 26 from Theater. The script tapped the edge to reveal controls and checked the foreground app and last activity time before each tap. No extra activity triggered the guard during the five minutes. All 11 captures showed the same series at 540p with changing frames. Episodes 27 and 28 resumed from saved positions. The run covered three automatic transitions and only parts of the four episodes.

| Episode | Seconds from launch | Playhead readings | Duration |
| --- | --- | --- | --- |
| 26 | 12, 48, 94, 124 | 0:10, 0:46, 1:32, 2:02 | 2:09 |
| 27 | 143, 170 | 1:29, 1:56 | 2:00 |
| 28 | 194 | 1:18 | 1:28 |
| 29 | 220, 246, 273, 300 | 0:17, 0:43, 1:10, 1:37 | 1:44 |

![Four captures from the same drama showing episodes 26, 27, 28 and 29 in order at 540p](screenshots/android-continuation.webp)

The [45 separate samples](measurements/plk110-1.0.7-continuation.csv) taken every five seconds covered 220 seconds of playback. All showed one 540×960 HEVC decoder. Process PSS ranged from 237.4 to 249.2 MiB with a median of 242.6 MiB. At seven and 22 seconds after returning to Theater, PSS was 229.6 and 228.0 MiB respectively, with no active video decoder. Brief stalls between observations could go undetected.

#### Leaving and reopening the player

When returning to Theater after the second run, Android logged `BufferQueue has been abandoned` followed by `MediaCodec UNKNOWN_ERROR`. Teardown had already started. In `mediacodec_embed` mode the decoder writes directly to the Flutter surface. mpv can acknowledge a stop command while still unloading video. The next build stops direct output and checks `idle-active` before [releasing the player](../lib/player_open_native.dart). If unloading continues, the delays add up to at most 504 ms. The player is released even if stopping or checking fails. [Teardown tests](../test/player_dispose_test.dart)

The rebuilt `1.0.7+1` package was installed in place. The PLK110 `base.apk` and local ARM64 release both had SHA-256 `90f7116cc806c6dcbacaa673d798df46c7758f60cdc2bdc90e27790b5241d4f4`. Comparing the extracted entries from the two APKs showed that only `lib/arm64-v8a/libapp.so` changed. The new build still uses the local debug certificate.

The same process opened, played and closed the player six times. The first two runs used a handoff link to start the episode 26 control from the beginning. The playhead moved from 0:11 to 0:25 and from 0:10 to 0:26. Reopening the four episodes in the profile table order gave 0:08 → 0:23, 0:10 → 0:25, 0:08 → 0:23 and 0:10 → 0:25. All 12 playback samples showed one HEVC decoder with a 540-pixel short edge. Process PSS ranged from 237.9 to 243.7 MiB with a median of 240.6 MiB. [Four captures after reopening](screenshots/android-reopen.webp) · [Raw data for 19 checkpoints](measurements/plk110-1.0.7-reopen.csv)

About a second after each return to Theater, the active video decoder count was zero. The six process PSS readings were 226.7, 227.3, 229.4, 232.2, 234.6 and 234.6 MiB. Seven seconds after the last exit, PSS was 232.6 MiB with no active video decoder. The script detected additional device activity and stopped before taking the 22-second reading. The captured app logs showed no recurrence of the buffer queue or MediaCodec errors. Each exit still logged one `deallocate()` warning from `Codec2-LegacyGraphicBufferAllocator`. The sixth exit reading was about 8 MiB above the first. More cycles over a longer period are needed to assess whether this growth persists.

#### Reproducing the measurements

To reproduce the measurements, start the app and run the [memory sampler](../tool/ci/android_memory.py) in a separate terminal. Change episodes during sampling, then return to Theater and leave the app running for at least 22 seconds.

```sh
python tool/ci/android_memory.py -s DEVICE --count 60 --interval 3
```

The tab-separated report uses seconds since the first sample. `pssKiB` comes from `TOTAL PSS`. `nativeKiB` and `graphicsKiB` come from `App Summary` and are included in the total. `count` covers active video decoders registered to this process. Memory and decoder queries run in sequence, so a transition may fall between them. A process restart, unsupported system report or missing metric causes an error. Page reclamation and shared memory accounting affect PSS. Sampling can miss transient peaks.

#### 1.0.7 device sample at the 540p default

On 2026-12-26 a PLK110 (Android 17, ARM64) ran the `SABLEEN_HONGGUO_DEVICE_SUITE` profile build. After excluding FlickReels, the test randomly selected two distinct shows per channel and a random later episode of each. All four opened on the first request for 540p. Each check required a session for the requested episode, decoded dimensions matching the selected short edge, `vo-configured=yes`, no active buffering and at least 12 seconds on the playhead. Startup runs from just before mounting the player to the first observation of video output and forward progress. Buffer ahead is the buffered endpoint minus the playhead at sampling time.

| Channel | Episode | Decoded size | Startup | Playhead | Buffer ahead |
| --- | --- | --- | ---: | ---: | ---: |
| Drama | *散了，也安生了*, 32 | 540×960 | 2,010 ms | 12.066 s | 23.692 s |
| Drama | *一把杀猪刀，供出女状元*, 13 | 540×960 | 595 ms | 12.100 s | 24.401 s |
| Animation | *伪人降临！我是全场唯一预言家第六季*, 35 | 960×540 | 836 ms | 12.033 s | 24.468 s |
| Animation | *烛九阴第九季*, 208 | 960×540 | 593 ms | 12.033 s | 24.468 s |

Eleven HEVC samples during those episodes showed process PSS of 235.5–253.6 MiB and one `c2.qti.hevc.decoder` each. The highest PSS sample during the separate recommendation swipe test was 334.5 MiB. The test swiped forward three times, back once and forward again. Both return visits reused the original sessions. After a Flutter memory pressure callback, the previous session returned 404, the current one remained readable and playback continued for three seconds without rebuffering. The tested loopback URLs stopped serving media after unmount. Android logged `deallocate()` warnings from `Codec2-LegacyGraphicBufferAllocator`. Their cause remains unknown. These short samples cannot establish a long-term memory trend.

Two chart premieres, *福运归途见真情* and *八零：悍夫娶个小福妻*, reached 12 seconds. The official pages for *不熟又怎样* episode 3 and *一场酒席，映出全村人的心意* episode 2 matched the requested identities. Neither published a standalone MP4. A simulated empty response produced a 5,006 ms interval between calls. Changing episodes cancelled the pending retry. This simulation checks timing and cancellation only.

#### 1.0.7 device retest before the change to 540p

On 2026-12-26 a PLK110 (Android 17, ARM64) ran the `1.0.7+1` release with `versionCode` `1000701`. The installed `base.apk` and the local APK had identical SHA-256 hashes, starting with `5e84fe379adec79b`. These two episodes reproduced earlier failures and are tracked separately from random samples.

| Episode | Player and device observations |
| --- | --- |
| *诚信第一，我在都市找老赖们收债*, episode 26 | The player showed the requested episode at 1080p. The playhead advanced from 0:00 to 0:10, 0:26 and 1:12 of 2:09. Process PSS at 0:26 was 267.4 MiB. |
| *和离后我带女儿横扫魔域*, episode 32 | After selection, the player showed six seconds left on the retry timer. Playback recovered automatically, reached 0:18 at 1080p and continued to 0:33 at 720p, out of 0:53. The two PSS samples were 275.6 and 259.1 MiB. |

All of these playback samples showed a single `c2.qti.hevc.decoder`. PSS came from `dumpsys meminfo`. Decoder counts came from the active resources for the app PID in `dumpsys media.resource_manager`. PSS includes video surfaces, graphics buffers and the runtime. One reading per resolution cannot establish the memory savings of a quality change.

#### 1.0.6 baseline

On 2026-12-26, one debug integration run on an Android API 35 x86-64 emulator sampled both official Hongguo channels at random. The run measured premieres, later episodes and website links separately. This build used only the older GET endpoint. Sampling of later episodes stopped at the first failure in each channel.

| Check | Result |
| --- | --- |
| Live chart premieres | *大侠刘海柱* and *六零小福星第七季* started in 9,405 ms and 8,536 ms respectively. Both played past 12 seconds and matched the published durations. |
| Recommended premieres | Three forward swipes, one backward swipe and one more forward swipe all reused prefetched sessions. Playback started in 617, 1,245, 532, 639 and 582 ms respectively. No rebuffering occurred in the three seconds observed after the last swipe. |
| Website links | Episode 2 of *她那么骄* and *一场酒席，映出全村人的心意* each matched an official page. Neither page published a standalone MP4. |
| Later episodes | Episode 26 of *诚信第一，我在都市找老赖们收债* and episode 32 of *和离后我带女儿横扫魔域* both failed. Playback lookups returned empty responses after cooldown. Both playheads and buffers remained at zero. |

#### Earlier device tests

In an earlier check, all 20 Hongguo drama files and 19 comic files in `assets/catalogs` were ten-second public previews. The same URLs can later serve longer cuts. One PLK110 profile run sampled one file from each catalog. The drama (360×640) and comic (640×360) started in 1,543 ms and 1,476 ms respectively. Both used `mediacodec` and passed pause, seek, completion, download verification and offline decoding checks. The same phone passed 11 ARM64 Rust tests, including a concurrency test that required eight distinct Range requests to reach a local test server at the same time. Version 1.0.7 later limited mobile prefetch to four. These device measurements describe the earlier builds.

On a physical PLK110 (Android 17, ARM64), the 1.0.5+1 profile build played 101 independently encoded two-second portrait CENC clips (720×1280) in order. The clips were copied to the device before timing began. All episodes reused one `Player` and reported `mediacodec-copy`. The test simulated Flutter memory pressure at episode 50. `dumpsys media.resource_manager` showed one `c2.qti.avc.decoder` at episodes 100 and 101 and zero after exit. History recorded all 101 completions. All 104 playback and prefetch URLs returned HTTP 404 after exit.

| Sample | Before | Ep. 1 | Ep. 20 | Ep. 40 | Ep. 60 | Ep. 80 | Ep. 100 | Ep. 101 | After exit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Process PSS (MiB) | 324.0 | 358.1 | 361.6 | 363.1 | 362.7 | 368.5 | 369.9 | 369.5 | 323.8 |

These `dumpsys meminfo` samples cover one run and include the test framework and graphics resources. Online availability and long-term memory trends require separate checks.

A separate profile run on the same PLK110 opened the 12 and 19 cataloged public episodes of two FlickReels titles individually and played each to 12 seconds. With playlist reuse, all 31 reported 1080×1920 and `mediacodec-copy`. Each unmount triggered the release callback and closed the local manifest port. Six seconds after the last unmount, process PSS was 335.9 MiB with zero active video decoders. Android logged four warnings about resources missing a `release` call during the combined tests. Their source remains unknown.

| Startup measurement | Episodes | Median | P95 (nearest rank) |
| --- | ---: | ---: | ---: |
| Open remote playlist directly | 25 | 11,963 ms | 19,924 ms |
| Reuse playlist, same episodes | 25 | 6,204 ms | 9,570 ms |
| Reuse playlist, all cataloged full episodes | 31 | 5,928 ms | 9,570 ms |

The remote playlist baseline ended after 25 samples. System logs showed the test Activity finishing and restarting in the same process, followed by `SIGSEGV` on a `libmpv` thread. The runs took place at different times and may reflect changes in network and server latency. The table measures per-episode startup only.

With `SABLEEN_VERIFY_PUBLISHER_AUTOPLAY=true` on the same device, the two titles advanced automatically 11 and 18 times. All 29 transitions used the prefetched `index.m3u8`. From the previous completion event to a configured video output and an advancing playhead, the median was 228 ms, P95 was 2,000 ms and the maximum was 2,797 ms. History recorded all 31 completions and all 31 manifest ports closed. Each playback sample showed one `c2.qti.avc.decoder` and process PSS ranged from 342.9 to 382.1 MiB. Exiting each title left zero video decoders, with PSS of 313.4 and 313.8 MiB respectively.

These profile measurements preceded the Android video reference fix. A separate Windows x64 check read all 358 segments in order through the app’s loopback HLS playlists and fed them to FFmpeg for audio and video decoding through EOF. Network interruptions and a test timeout left 12 verified episodes on the first run. The other 19 passed on the second run. Across all 31 episodes, the 862,172,136 bytes matched the per-episode catalog sizes and SHA-256 digests. The largest difference between decoded and catalog duration was 61 ms.

After the fix, a PLK110 profile run switched from 720P to 360P and back while paused, reopened the player and played four CENC clips in sequence. The log showed five `newGlobalRef` and five `deleteGlobalObjectRef` calls. Android also reported dropping log lines under load, so the counts alone cannot establish long-term memory behavior.

The post-fix autoplay run reused prefetched playlists for all 29 transitions across both titles. Of those, 22 took under 300 ms. The median was 227 ms, P95 was 2,836 ms and the maximum was 3,244 ms. All 31 completions were recorded and all manifest ports closed. Each episode sample showed one hardware decoder and PSS of 340.7–384.0 MiB. After each title, decoder counts returned to zero and PSS was 346.0 and 345.0 MiB respectively. The first segment can still be downloading when the player takes over a playlist.

The 1.0.5+1 ARM64 release APK (SHA-256 prefix `3f0ec876989549d6`) opened three handoff links on the same phone through the production entry point. The run covered a cold start, a return to the catalog before exit, and a rapid double Back followed by relaunch. `MainActivity` was recreated 129 ms and 111 ms after destruction. All three plays used the same process, hid both system bars and showed one hardware decoder. The baseline crash did not recur. About seven seconds after each measured return to the catalog, the decoder count was zero and process PSS was 244.7 and 277.3 MiB respectively. Android still logged two missing `release` warnings during the last playback.

A temporary profile build repeated the same sequence with `StrictMode.VmPolicy.Builder.detectLeakedClosableObjects()` enabled. It captured one warning for `InsetsSourceControl`, with Android’s `SurfaceControl.finalize()` on the stack. This run created and disposed three video outputs and created and deleted three JNI global references. Earlier warnings lacked stack traces, so their origin remains unconfirmed.

The 1.0.4 universal release APK (build 6, SHA-256 prefix `b941a91bfe04438e`) played *极限营救，谁也别碰我女儿* at 1080P on an Android 17 x86_64 emulator (720 × 1600, SwiftShader). The run used one process, with seeks in episode 1 followed by resumed playback and automatic advance to episode 2. The table reports `TOTAL PSS` from `dumpsys meminfo` and the count of active video decoders for the process from `dumpsys media.resource_manager`.

| Sample | PSS (KiB) | Decoders |
| --- | ---: | ---: |
| Home | 159565 | 0 |
| Episode 1 at 0:25 / 2:29, paused | 176302 | 1 |
| Episode 1 at 1:45 / 2:29, paused | 179906 | 1 |
| Episode 1 at 2:06 / 2:29, paused | 179878 | 1 |
| Episode 2 at 0:08 / 2:22, paused | 178624 | 1 |
| 7 seconds after leaving the player | 179989 | 0 |

All playback samples reported `c2.goldfish.hevc.decoder`. These process-wide measurements from a single emulator run cannot isolate cache memory or establish hardware decoder performance on a handset.

On the same emulator configuration, the 1.0.4 x86_64 release build (4011, SHA-256 prefix `b550885af537b254`) opened *搭讪之王* episode 1 through a handoff link. Two consecutive swipes advanced to episode 3. A seek near the end led to automatic playback of episode 4, followed by a swipe to episode 5. All samples came from one process before the change to show the poster immediately between episodes of the same series.

| Sample | PSS (KiB) | Decoders |
| --- | ---: | ---: |
| Episode 1 at 0:27, paused | 191352 | 1 |
| Episode 3 at 0:01, paused | 188536 | 1 |
| Episode 4 at 0:06, playing | 192092 | 1 |
| Episode 5 at 0:03, paused | 187300 | 1 |
| 7 seconds after leaving the player | 183714 | 0 |

On the same emulator, a handoff link cold-started build 4011 (SHA-256 prefix `86c617f3ec65783a`) on episode 1 of *搭讪之王*. Two consecutive swipes while the timeline showed `0:27 / --:--` started episode 3 from the beginning. A seek to 1:46 / 1:57 led to automatic playback of episode 4. After leaving the player, history showed episode 4 at 0:44. All samples below came from the same process.

| Sample | PSS (KiB) | Decoders |
| --- | ---: | ---: |
| Episode 3 at 0:14, playing | 180497 | 1 |
| Episode 4 at 0:33, playing | 188566 | 1 |
| 7 seconds after leaving the player | 182840 | 0 |

### Android handset measurements

The release APKs played *宝鼎少年传* at 1080P on a PLK110 running Android 17 on ARM64. Each run used one process. Swipe from episode 1 to episode 2 and back, waiting 12 seconds after each swipe and 7 seconds after leaving the player. The table shows `TOTAL PSS` in KiB from `adb -s SERIAL shell dumpsys meminfo com.blue.sableen`.

| Build | Home | Episode 1 | Episode 2 | Back to episode 1 | After exit |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1.0.3 (2004) | 190310 | 343881–363445 | 352270 | 356630 | 236533 |
| 1.0.4 (2006, `nextjson` 0.1.5) | 233903 | 263664 | 264006 | 266480 | 238655 |
| 1.0.4 (2006, `nextjson` 0.1.6, 1×) | 235582 | 269098 | 269137 | 272985 | 242390 |
| 1.0.4 (2006, `nextjson` 0.1.6, 1.5×) | 230079 | 267372 | 268166 | 266207 | 237201 |

Both build 2006 APKs in the table predate the addition of same-quality mirrors. Their SHA-256 prefixes are `ae51315e30c1089a` (0.1.5) and `eaf9722cdf53bc39` (0.1.6). The handset frame intervals and decoder observations below also refer to `eaf9722cdf53bc39`.

At 1× the 0.1.6 build used 81.2 and 81.7 MiB less PSS than build 2004 after the two swipes and 5.7 MiB more after exit. Resume points and sampling times on the home screen and in episode 1 varied across runs. In a separate cold start with 0.1.6, home PSS measured 227373, 197546 and 196667 KiB at 7, 15 and 30 seconds. The `.apk mmap` contribution dropped from 71413 to 38045 KiB. Use the same delay after a cold start for home screen comparisons.

Read actual presentation timestamps for the playback SurfaceView with `adb -s SERIAL shell dumpsys SurfaceFlinger --latency LAYER`. All three playback samples with 0.1.6 at 1× had a median interval of about 33.2 ms. Intervals above 50.5 ms accounted for 0/61, 0/62 and 1/61 respectively. These short samples cover one handset and source. [Playback integration tests](../integration_test/playback_test.dart) · [Presentation tests](../test/playback_presentation_test.dart)

On a PLK110, two consecutive swipes took *魔神人生:弃子问天第三季* from episode 1 to episode 3 with the ARM64 release build of 1.0.4 (2011, SHA-256 prefix `a29fefb666b999a4`). The same process reported 280585 KiB PSS during episode 1 and 285338 KiB during episode 3. Both samples showed a single `c2.qti.hevc.decoder` instance. Playback later stalled during episode 3 and triggered a retry. This build predates support for swiping during retries.

### Android emulator measurements

The universal APK (SHA-256 prefix `6f591c6ca2cbbc32`) played *搭讪之王* at 1080P and 1× on an Android 17 x86-64 emulator. Home PSS was sampled 15 seconds after a cold start. Each playback sample was taken 12 seconds after opening or switching episodes, before pausing to confirm the episode number. No decoder was active at either post-exit sample. The emulator used SwiftShader and reported zero `Graphics` memory in `dumpsys meminfo`. Compare these values only within the same emulator environment.

| Metric | Home | Episode 1 | Episode 2 | Back to episode 1 | 7 s after exit | 20 s after exit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| TOTAL PSS (KiB) | 164162 | 175201 | 175256 | 176525 | 170622 | 169646 |

## Native CENC

On each encrypted episode and its encrypted renditions, configure the media HTTPS `url`, ciphertext `bytes` and `sha256`, and the publisher’s HTTPS `clearKeyUrl`. Rust reads and deduplicates KIDs from `tenc` and sends a JSON POST with `type` set to `temporary`. The endpoint must return a `keys` array of JWKs with `kty` set to `oct`, using unpadded base64url for `kid` and `k`. [Catalog validation](../rust/src/api/library.rs) · [License exchange](../rust/src/cenc/license.rs)

The native proxy supports non-fragmented MP4, `cenc` AES-CTR, inline `senc` in `stbl`, 8- or 16-byte IVs, and whole-sample or subsample encryption. It restores the format from `frma` and replaces protection information and the applicable auxiliary tables with equal-length `free` boxes to preserve offsets. [MP4 and byte-range implementation](../rust/src/cenc/)

### Hongguo app playback

The 1.0.7 investigation compared behavior with [beilunyang/openhongguo at 7df167c](https://github.com/beilunyang/openhongguo/tree/7df167c9572e7c12ed00f009bb212190eb7175f6) and [zfdang/hongguo-open-player at a97ce02](https://github.com/zfdang/hongguo-open-player/tree/a97ce029484ef74943778523e6ea6f975a3961ec). The old GET path returned empty responses twice for the episode 26 control. The newer request returned five renditions and a duration of 129,467 ms. Concurrent media reads then exposed a separate TLS handshake failure. The regression checks source lookup, byte ranges and decoding separately. A playback pass requires both video output and playhead movement.

Foreground playback and prefetch share an in-flight lookup for the same guest, episode and proxy route. The validated model cache uses the same key. Routes containing credentials bypass both registries. Each caller selects its own rendition and receives a separate playback token. The registry removes completed requests immediately. Later calls can use the model cache or start another lookup. [Concurrent lookups](../rust/src/hongguo/api.rs)

For premieres without bundled URLs, native clients check the official player page first. For later episodes, foreground playback can check the website after an empty lookup, a local cooldown or an incompatible source. Page requests use HTTPS on `hongguoduanju.com` with redirects disabled and a 1 MiB limit. The client checks the episode ID in `accessibleEpisodeTargets`, public availability, episode number, series membership and reciprocal `TVEpisode` and `VideoObject` references in JSON-LD. It accepts only an explicitly published 360p MP4 for that episode. When summaries are absent, `publicVideoSeo.durationSeconds` supplies the duration. [Public source validation](../lib/hongguo_public.dart)

When the website lists both a season and a series, the episode must belong to the current season and both must point to the same series. Concurrent requests share the same page. The in-memory cache retains up to 24 results for three minutes and clears on cache cleanup or memory pressure. Refusals and invalid metadata stay cached for this interval. Timeouts and network failures release the entry immediately so a later foreground request can try again.

When the complete list fails to load and no known episodes exist, the client can open a verified website premiere temporarily. This selection stays out of the complete series cache, preserves requests for other episodes and cannot trigger a season transition for a multi-episode title.

Some episodes have a website player without a published media file. Foreground playback checks the episode ID, alias, series URL, episode URL and episode number against the JSON-LD `WebPage` and `BreadcrumbList`. During a cooldown or after a failure, viewers can choose to open the verified episode page. If verification fails, the button links to the series details. The app never launches a browser automatically or sends a webpage URL to the decoder.

The native player reads compatible muxed MP4 directly. Playback lookup skips ByteVC2 and continues looking for compatible renditions. An available public preview can play when the episode has no compatible full-length rendition. Duration is playback metadata, and the App lookup file size limit is 512 MiB. The offline catalog maintenance tool converts ByteVC2 sources. [Rendition selection](../rust/src/hongguo/playback.rs) · [Preview fallback](../lib/native_stream.dart)

Native episode lookup checks the website’s `vid_list` against the structured episode count for the same series. When the public list is missing, contains opaque aliases or fails validation, the client requests signed App detail through the guest session. The App response must identify the requested series and provide the declared number of episodes with unique IDs and consecutive indices. Disabled entries retain their place in the published order. Independently verified full episodes remain available. An empty response body gets one immediate retry on the same session. [Website detail parser](../rust/src/api/discovery.rs) · [App episode validation](../rust/src/hongguo/api.rs)

Playback lookup first sends a gzip POST to `/novel/player/multi_video_model/player/v1` in the 7.4.3.32 client layout. The body names the requested episode through `mixed_video_id_map["1004"]` and pins `device_level` to 1 so the service does not downgrade every rendition to ByteVC2. Query order, encoding and the compressed body are signed together. Rust produces `x-medusa` with a real-device layout and all-zero risk flags, along with `x-helios`, `x-khronos` and `x-ss-stub`; it sends none of the legacy `x-argus`, `x-ladon` or `x-gorgon`. The query keeps `_rticket` in its captured slot and advances only the millisecond offset needed to select an implemented V5 digest branch. An empty response gets one freshly signed retry after 300 ms. The lookup then falls back to the original 7.4.3.32 `video_tab` GET layout, trying `api5-normal-sinfonlineb`, `api5-normal-hl` and `api5-normal-lf` in order. Both response shapes are read from `data.video_model_data[episode ID].video_model`, `data["1004"][episode ID].video_model` or `data[episode ID].video_model`. Rust caches up to 64 raw models in memory for 180 seconds and remembers the working GET host per guest installation for 600 seconds. It follows up to four HTTP 301/302/303/307/308 redirects to HTTPS hosts under `fqnovel.com` or `snssdk.com`. At the same quality, it prefers H.264 over HEVC and skips ByteVC2. An unrecoverable media-session startup error clears that episode’s cache.

Guest registration, App search and episode details each have a process-wide cooldown of 60 seconds by default. Playback uses a separate five-second default per guest installation. Empty responses from all playback endpoints, HTTP 429 and business rejections start this cooldown. A longer `Retry-After` takes precedence. Concurrent responses cannot shorten an existing wait. HTTP 401 and 403 end the current lookup immediately. Any attached `Retry-After` still applies to later requests. An installation registered in the last 15 seconds first retries an all-empty result once after 1.5 seconds. [Cooldown handling](../rust/src/hongguo/cooldown.rs)

Warmup and staged prefetch never rotate the guest. A foreground lookup with an existing profile can refresh the guest once for `EMPTY_RESPONSE`, an empty-playback cooldown, or specific session errors (`110001`, `263175`, `263176`), at most once every 30 seconds. Explicit HTTP 429 responses, other `Retry-After` values and local-only cooldowns never trigger a replacement guest. `RATE_LIMIT_COOLDOWN` pauses background App lookups. A cooldown expiry can requeue each speculative entry once. For explicit waits of 1–120 seconds the player schedules a single retry and shows “Reloading” without an error panel or countdown. The native layer continues to enforce longer waits. Prepared sessions, website MP4s and offline files remain available. [Guest session](../lib/hongguo_playback.dart) · [Native source preparation](../lib/native_stream.dart)

Multi-quality sources default to 540 pixels on the short edge. Foreground playback, warmup and staged prefetch share this preference. The picker shows both the short edge and the pixel dimensions. Manual selection requires an exact match. The original source stays active if preparation fails. Later episodes use the next lower quality when the selected one is missing, or the lowest available if all are higher. Closing the player clears the preference. Single-quality public videos, explicitly chosen offline files and previews retain their original size. [Source selection](../rust/src/hongguo/playback.rs) · [Quality picker](../lib/video_quality.dart)

While preparing encrypted media, the client can try one publisher-provided HTTPS mirror of the same rendition if the connection drops or times out, the file is unavailable, or the primary server cannot serve the requested byte range. The initial probe permits only one HTTPS 302 redirect from `*.qznovelvod.com` to `*.bdcgslb.com`; other targets never reach a session. Each new address gets a separate system proxy lookup and a single-use token within the same 30-second deadline. Once open, a read session follows up to four 301/302/303/307/308 redirects among HTTPS hosts under `*.qznovelvod.com`, `*.fqnovelvod.com`, `*.douyinvod.com` and `*.bdcgslb.com`. Access denials, `Retry-After` and empty responses are not followed. Cross-host redirects stop sending the original `If-Match`, while every response must still pass strong-ETag, range, encoding and length checks. Media connections present a browser-shaped TLS ClientHello so CDN edges do not reject concurrent range handshakes with a TLS decode alert. HTTP 403, 429 and errors with `Retry-After` stop the preparation handoff. [Request handling](../rust/src/http.rs) · [Session management](../rust/src/hongguo/api.rs)

On the PLK110, `adb shell dumpsys media.resource_manager` reported `c2.qti.hevc.decoder` for all five sizes of *宝鼎少年传* episode 1 (1920×1080, 1280×720, 960×540, 854×480 and 640×360). Build 2006 with `nextjson` 0.1.6 stayed paused at 1:51 through every change and carried 360P over to episode 2. The process held no active decoder 7 seconds after exit. After an app restart, episode 2 opened at 1080P and retained the 1.5× playback speed.

On the same emulator, build `6f591c6ca2cbbc32` stayed paused at 0:38 throughout a switch from 1080P to 720P, 540P, 480P and 360P in episode 1 of *搭讪之王*. The dimensions reported by `c2.goldfish.hevc.decoder` matched the quality picker. Episode 2 opened at 360P. The process held no active decoder 7 seconds after exit. On the earlier universal build `d86ad7b91023dfc2`, a failed first switch to 480P preserved the paused 540P stream at 0:16. Selecting 480P again succeeded.

The native regression uses the first two episodes of *搭讪之王*, starting with `7706112726304558105`. It checks the 540p default, pauses at 12 seconds and switches to 1080p, 720p, 540p and 360p in sequence. After resuming, it checks playback during a failed switch, a successful change to 480p, revocation of the previous session and the next episode’s quality. The mirror test selects a rendition the publisher currently offers, routes its primary request through a closed local proxy port, and checks same-rendition fallback and session cleanup. Keep the app in the foreground. The tested renditions and mirror must be available online. To test Android, replace `windows` with a device ID from `flutter devices`.

```powershell
flutter test -d windows --dart-define=SABLEEN_VERIFY_LIVE_QUALITY=true '--name=Live Hongguo (quality|mirror)' integration_test/playback_test.dart
```

Native clients cache episode lists for up to 12 titles for 12 hours. Progress, favorites and recent search history are stored on the device. Web builds use the catalog’s public previews and verified media. Available resolutions depend on the files supplied for each episode.

```powershell
$fixture = (Resolve-Path rust/tests/data/cenc-av.mp4).Path
flutter test "--dart-define=SABLEEN_CENC_TEST_FILE=$fixture" --name="Native theater|Consecutive swipes|Swiping during a retry" integration_test/playback_test.dart -d windows

$env:SABLEEN_HONGGUO_LIVE_EPISODE = "7706514645208534041"
cargo test --manifest-path rust/Cargo.toml hongguo:: -- --ignored --nocapture
```

Live tests use temporary guest installations. `live_anonymous_playback_decodes` reports the available sizes and the selected short edge in pixels, then runs FFmpeg to decode the first three seconds of video and audio from the local proxy. It looks for `ffmpeg` on `PATH` by default. Set `SABLEEN_FFMPEG` to specify the executable path.

The Rust MP4 loopback proxy sends `Connection: close` on each response and closes the connection when the body finishes or an upstream read fails. GET and HEAD preserve byte ranges and response lengths. An offline regression requests persistent HTTP and returns HTTP 302 for every attempt to fetch the second block. It checks the retry count, premature EOF, and a valid range read through a new connection to the same session. `live_anonymous_proxy_rewrites_the_container` checks the complete response length and MP4 structure. The Flutter integration test enables persistent HTTP in the player and verifies that bounded retries restore decoding and retain the playback speed after a silent origin and a transient lookup failure.

## Web deployment

The Web distribution contains the Flutter frontend, Rust Wasm and an offline application shell. Run `sableen-ci stage-web build/web` after building Flutter to generate the service worker and its asset digests. Serve the app over HTTPS with HTTP byte ranges, `application/wasm`, `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: credentialless`. [Web workflow](../.github/workflows/stable.yml) · [Offline asset staging](../tool/ci-rs/src/web.rs)

The service worker uses `credentials: omit` and `cache: no-store` for playback. Cross-origin full episodes and HLS segments require anonymous CORS. Cross-origin downloads also require exposure of the `Content-Range` response header. Public Hongguo 360P previews support direct embedding in a video element. The browser restricts script access to the response and may fetch the entire clip at once. [Media request policy](../web/sableen-stream.js)

When a prefetched MP4 starts, the player cancels outstanding prefetch requests for that file, passes complete blocks to the service worker and enables anonymous CORS on the video element. The browser can then request network ranges from the end of the prefix. Switching to a regular source clears the attribute, preserving direct embedding of public previews. If a media error arrives before the first position update, the player checks the current element and retries up to twice. A final position event after the error cannot cancel the retry. [Browser video element](../lib/web_video.dart)

### Chrome regression checks

On 2026-12-26, the `1.0.7+1` Web release passed integrity checks for 47 bundled files and 82 offline resources. In the first offline test the streaming service worker retained control and the offline worker failed to take over within 120 seconds. The test now returns to Theater and releases the audio element before installing the offline worker. It passed twice with the original timeout and assertions. This verifies takeover while idle. Updates during continuous playback remain untested.

At 51% and 81% of the fixture, contiguous prefixes for the next three episodes measured 1.5, 1 and 0.5 MiB, then 2.5, 2 and 1.5 MiB. Autoplay continued episode 2 from byte offset 2,621,440. Bidirectional swipes, quality changes, downloads, offline playback and picture-in-picture passed. A separate online check sampled three drama premieres at 360×640 and three animated premieres at 640×360. The Web sample covers public videos only.

Run the Chrome checks from the project root. The script loads the release build and uses the Theater button when the startup player appears. The consecutive search check waits for the editor to restore its text and verifies both queries against fixed chart and search responses. The Android smoke test uses system Back to leave the startup player, then checks the catalog channels. [Chrome checks](../tool/ci/web.cjs) · [Android checks](../tool/ci-rs/src/android.rs)

During an upgrade the service worker verifies and caches up to eight files and 8 MiB per batch. Larger files are processed individually. If installation fails, the worker removes the incomplete cache and the previous worker continues serving the app. The origin needs room for both caches during installation.

Staging records the offline worker filename for the asset manifest in the `offline_worker` field of `version.json`. For users with an offline cache, **Update and reload** registers the worker at that URL and waits for activation before reloading. Deploy `version.json` and the worker it names together with the rest of the archive.

The update check installs a test predecessor that caches only `index.html` and keeps serving it at the fixed script URL. It simulates a GitHub release followed by site deployment, checks both `version.json` responses, and uses **Update and reload** to install the new worker from the archive. It verifies the page controller, a new document, cache replacement, and offline catalog startup. On failure, check `Update request`, `Worker error`, and `Worker transitions`.

```sh
npm ci --prefix tool/ci --ignore-scripts
SABLEEN_VERIFY_PLAYBACK=false node tool/ci/web.cjs build/web
```

In the same shell, check public preview decoding in both channels, single-resolution labels, playback speed across titles and picture-in-picture when supported.

```sh
SABLEEN_VERIFY_PLAYBACK=false SABLEEN_VERIFY_PREVIEWS=true node tool/ci/web.cjs build/web
```

Set `SABLEEN_VERIFY_PREVIEWS=only` to run just the official Hongguo playback check. Each run draws three titles from each channel and plays full episodes through the twelve-second mark before checking the controls.

When the publisher audit is disabled, the Web workflow generates portrait and landscape clips in a temporary copy of the unpacked release and recomputes the offline asset digests. At 51% and 81% of episode 1, Chrome checks that the byte ranges for the next three episodes grow without gaps or overlaps. It plays the fixture at 0.25× during sampling and checks that the episode and stage still match. It then restores 1× and checks that autoplay requests episode 2 from the end of the cached prefix. The test also covers swiping in both directions, episode selection, quality changes while paused, resume, download SHA-256 and decoded dimensions after reopening offline. The test removes the temporary copy on exit. To run it locally, put `sableen-ci` and FFmpeg with `libx264` and AAC support on `PATH`. Full-episode verification still requires a verified publisher feed. [Test media](../tool/ci/web-playback.cjs) · [Chrome checks](../tool/ci/web.cjs)

```sh
node tool/ci/web-playback.cjs build/web
```

### Local Web server

`sableen-media-core` uses `#![no_std]`, forbids `unsafe` and depends only on Rust’s `core` and `alloc`. The [range core](../rust/media-core/src/lib.rs) parses HTTP byte ranges and bounds block sizes. The [MP4 index](../rust/media-core/src/mp4.rs) borrows sample tables from `moov`, reads sample sizes on demand, indexes CENC spans and computes audio and video prefetch boundaries. Native code handles file I/O, networking and keys. The Web server shares the range parser and answers small HEAD ranges from metadata and a static slice.

The local service below provides static assets, live charts, search and cast credits. It listens on `127.0.0.1:8080` by default, with an override through `SABLEEN_LISTEN`. In production, forward `/api/discovery`, `/api/search` and `/api/series/{id}/cast` under the app’s HTTPS origin. Web search uses the public website index and retains local matches when the index is unavailable. The optional `SABLEEN_MEDIA_DIR` points to media cleared for distribution, which the server exposes as read-only MP4 resources with Range support under `/authorized-media/`. [Web server](../rust/src/bin/web.rs)

```sh
cargo run --release --locked --manifest-path rust/Cargo.toml --features web-server --bin sableen-web -- build/web
```

## Publisher delivery and verification

Set `SABLEEN_PUBLISHER_FEED` to a directly accessible HTTPS feed. Its top-level object contains integer `version` (`1`) and an `episodes` array. Each episode specifies `seriesId`, `episodeId`, a one-based `episodeNumber`, the full cut’s `durationMs`, and a `files` array containing HTTPS `url` and `sha256` pairs. Preserve published order and existing identifiers, and cover the entire published season. Full source audits require at least one Full HD rendition per episode and coverage of each cataloged rendition. Prefer H.264 with HTTP 206, anonymous CORS and exposed `Content-Range` for files streamed on the Web. [Feed schema](../tool/publisher_feed.py)

```sh
python tool/publisher_feed.py inventory publisher-inventory.json
python tool/publisher_feed.py check
python tool/refresh_catalogs.py
python tool/ci/check_streams.py --require-episodes --report source-measurements.json
```

`check_streams.py` requires curl, FFmpeg and ffprobe. It verifies episode order, byte counts, digests, duration, resolution and decoding near the end. For a single season, use `--series SERIES_ID` on the inventory export, refresh and verification commands. Use `check_flickreels.py --check-catalog` to validate bundled native HLS records offline, or specify `--series SERIES_ID --episode NUMBER --report REPORT.json` to check a particular episode. `audit_public.py --report REPORT.json` records official entries, duration, decoded frames and comparisons of HTTP 206 samples at different file offsets. [Media verification](../tool/ci/check_streams.py) · [HLS verification](../tool/ci/check_flickreels.py) · [Public entry audit](../tool/ci/audit_public.py)

Use `--season-metadata` to refresh verified series relationships and season numbers, and `--guest-pages` to refresh official episode links. For SDR ByteVC2 media with a compatible decoder, the conversion tool can create an H.264 rendition and verify frame counts, dimensions and track boundaries. [Catalog refresh](../tool/refresh_catalogs.py) · [Compatibility conversion](../tool/transcode_bytevc2.py)

The [prefetch tests](../test/playback_prefetch_test.dart) cover both thresholds, season and title boundaries, consecutive skips, recovery after failed warmup, capacity limits and duplicate HLS requests. The live Hongguo test checks that sessions for episodes 2 through 4 open in order, autoplay and swipes reuse prepared sessions, memory pressure releases pending media and all four addresses are revoked on exit. Replace `DEVICE` with an identifier reported by `flutter devices`.

```sh
flutter test --no-pub test/playback_prefetch_test.dart
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PREFETCH=true --name="Hongguo reuses" integration_test/playback_test.dart -d DEVICE
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PREFETCH=true --dart-define=SABLEEN_VERIFY_LIVE_SEASONS=true --name="Live Hongguo index" integration_test/playback_test.dart -d DEVICE
```

The native HLS test opens each FlickReels title by edition ID, plays at least 12 seconds of episode 1 and seeks to four seconds before the end. Add `--dart-define=SABLEEN_VERIFY_PREFETCH=true` to play another 12 seconds from the 51% mark and check that episode 2 uses the local streaming playlist. The test also checks saved progress, download integrity, concurrent opens and cleanup. On Android it verifies that the offline playlist references only the verified file. The test needs a reachable publisher endpoint and CDN. [Playback integration test](../integration_test/playback_test.dart)

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_PUBLISHER_STREAM=true --name="Guest plays past ten seconds" integration_test/playback_test.dart -d DEVICE
```

The catalog test loads the application's bundled library and checks each published episode ID in every native edition for a selectable full episode. It fails on gaps and reports the available and total episode counts for each incomplete edition. Add `--dart-define=SABLEEN_VERIFY_LIVE_CATALOG=true` to the first command to include dramas and animated series from the current charts. The second command fetches every bundled FlickReels episode, decodes audio and video to the end, and checks duration, byte count and SHA-256.

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_FULL_CATALOG=true --name="Every catalog episode has a selectable full-length source" integration_test/playback_test.dart -d DEVICE
python tool/ci/check_flickreels.py --report full-episode-decode.json
```

The following command opens a new native player for each available full episode. Timing starts when the theater mounts. Every 250 ms the test checks for a positive playhead, completed buffering, a positive video width, a duration within one second of the catalog and `vo-configured=yes`. It logs the first matching sample as `startupMs`, along with the decoder and whether playback used a local manifest. Each episode in the current catalog must reach 12 seconds. After unmounting, the test waits for the player release callback and checks that the local manifest port has closed.

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_ALL_FULL_MEDIA=true --name="Each available full episode plays in the theater" integration_test/playback_test.dart -d DEVICE
```

## Stable releases

A push to `main` starts the [release workflow](../.github/workflows/stable.yml). GitHub Actions runs quality and source checks, then builds and tests Android, Windows, Ubuntu and Web. Once all checks pass, it verifies each builder’s SHA-256 digest, generates `SHA256SUMS` and build provenance, and checks every uploaded asset before publishing the draft. Pull requests only run checks. For a manual release, select `publish_release` on `main`.

Tags include the full Flutter version from [pubspec.yaml](../pubspec.yaml). Changing `1.0.7+1` to `1.0.7+2` increments the Android `versionCode` from `1000701` to `1000702`. Update `versionName` and `versionCode` in the [HarmonyOS manifest](../ohos/AppScope/app.json5) to match. CI checks both fields. Build numbers range from 1 to 99. Cargo and Podspec versions stay at `1.0.7` for a build-only change. A new base version can start at `+1` again.

Reruns skip published versions and preserve their tags and assets. If an upload stops, rerun the same commit to resume its Actions draft. An existing tag must point to that commit. The publisher rechecks the tip of `main` before making a release public. An older build cannot replace a newer full version as Latest. [Rust release tooling](../tool/ci-rs/src/release.rs)

Android signing requires repository secrets `ANDROID_RELEASE_KEYSTORE` and `ANDROID_RELEASE_PASSWORD` and the variable `ANDROID_RELEASE_CERT_SHA256`. The key alias is `sableen`. The emulator checks decoding, autoplay and completion history across 101 episodes using the 48×32 fixture. It then installs the separately signed universal APK and checks both channels. Only emulator startup or transport failures trigger a fresh emulator. The Ubuntu job installs the DEB and its dependencies in a clean 24.04 container, checks `libEGL.so.1` and `libGLESv2.so.2`, then installs Xvfb to verify the application window.

For macOS publication, set `MACOS_CERTIFICATE` to a base64 Developer ID Application PKCS#12 and `MACOS_CERTIFICATE_PASSWORD` to its password. Set `MACOS_NOTARY_KEY` to the base64 App Store Connect `.p8` key and provide `MACOS_NOTARY_KEY_ID` and `MACOS_NOTARY_ISSUER_ID`. The packaging script signs the app and its embedded code, submits it to Apple, staples the ticket and checks the extracted copy with Gatekeeper. [macOS packaging](../tool/ci/macos-package.sh)

With these credentials configured, set the repository variable `SABLEEN_RELEASE_MACOS=true` to include macOS in automatic releases. Use `build_macos` for manual runs. Selecting macOS for publication requires successful signing, notarization and tests. The independent `build_apple` option adds iOS compilation and simulator tests. Unsigned iOS builds stay out of the release.

Configure `SABLEEN_REQUIRE_FULL_SOURCE_AUDIT=true` or `SABLEEN_PUBLISHER_FEED` in repository variables to require the full publisher audit before publication. It checks season coverage and measures batches of up to 200 episodes against the same feed digest. Failed audits block release. See `source-plan` and `source-measurements-*` for diagnostics. The standard workflow tests the application and bundled media with the CENC fixture. The source audit additionally verifies authorized full-duration media, its renditions, and the corresponding online and offline playback. [Source audit](../tool/ci/check_streams.py)
