# Local builds, media integration and releases

[简体中文](development.md) · [Project overview](../README_EN.md)

## Local builds

CI pins Flutter `3.50.2`, Dart `3.14.2`, Rust `1.99.1` and flutter_rust_bridge `2.13.0`. The Rust `sableen-ci` tool checks versions, verifies packages, and publishes releases. The existing media maintenance scripts and their tests use Python 3.11 or later. Restore the Flutter and Cargokit dependencies from their lockfiles at the repository root. CI checks release version alignment across Flutter, Rust, the FFI plugin and Apple pods. The application build number comes from `pubspec.yaml`. [Toolchain setup](../.github/actions/setup/action.yml)

```sh
flutter pub get --enforce-lockfile
dart pub get --directory rust_builder/cargokit/build_tool --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub test
cargo +1.99.1 fmt --check --manifest-path rust/Cargo.toml
cargo +1.99.1 clippy --locked --manifest-path rust/Cargo.toml --features web-server --all-targets -- -D warnings
cargo +1.99.1 test --locked --manifest-path rust/Cargo.toml --features web-server
cargo +1.99.1 test --locked --manifest-path tool/ci-rs/Cargo.toml --all-features
python -m unittest discover -s tool/ci -p 'test_*.py'
```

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

To build only for ARM64, run `flutter build apk --release --target-platform android-arm64 --split-per-abi`. The output is `build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`. Flutter adds an offset to the version code for each ABI. For `1.0.4+6`, the ARM64 APK has `versionCode` 2006 and the universal APK has 6. An in-place update also requires a version code at least as high as the installed one. When given an APK, `verify-assets` checks for all three architectures in the universal build.

After a cold start, `sableen-ci android-catalog` checks the selected chip and visible cards in For You and both Hongguo channels. Once the publisher audit passes, CI runs `android-offline` on a dedicated emulator. The test locates each title by name and downloads the selected episode. It disconnects the emulator, restarts the app and opens the same episode from Downloads. It checks for the absence of a default network before and after playback.

Android CI runs an API 35 emulator on Xvfb with Mesa llvmpipe software OpenGL rendering and the emulator's Vulkan feature disabled. The first attempt uses emulator 37.3.10. The script waits for ADB and the package manager before running the playback integration tests. An emulator launch failure, a known Dart VM or DDS startup connection error, or an incomplete test with a confirmed ADB disconnect triggers one full rerun of the playback and distribution checks on emulator 36.6.11 with a fresh AVD and a separate port. A failed test assertion fails the job immediately. After a primary failure, CI uploads the available test output, screenshots, emulator logs and host diagnostics before launching the fallback emulator. A fallback failure produces its own diagnostic artifact. For local runs, `SABLEEN_CENC_TEST_FILE` can point to a fixture URL reachable from the emulator. [Android checks](../tool/ci/android-smoke.sh)

On Android, background SHA-256 verification of a FlickReels download also records MPEG-TS video access points and timestamps. Opening the verified episode creates a local HLS byte-range playlist that references only the adjacent `.ts` file. This lets the decoder start at the preceding keyframe when resuming or seeking, without transcoding or copying the media. Removing the download also removes the playlist. [Download queue](../lib/download_queue.dart) · [Local HLS index](../lib/offline_hls.dart)

The local playlists for the first episodes of *少夫人来自东北3* and *十八岁太奶奶驾到，重整家族荣耀第五部* measured 2,179 and 1,941 bytes respectively. Both preserved the audio and video stream hashes, packet sizes and timestamps. Using FFmpeg `-copyts` to retain source timestamps, the check sampled 11 positions per episode, including 42 ms, 5.282 seconds and both sides of the 10-second segment boundary. Three consecutive frames at each position matched the corresponding sequential decode after scaling to 96×168.

The test compares online and offline playback with publisher reference frames. For FlickReels HLS, it checks the byte count and SHA-256 of the concatenated segments against the catalog before extracting the reference frames. During offline playback it also pauses, rewinds to the start, resumes and checks for two distinct frames again. [Android checks](../tool/ci/android-smoke.sh) · [Offline playback verification](../tool/ci-rs/src/android/media.rs)

On an Android 17 x86-64 emulator, the universal APK (SHA-256 prefix `6f591c6ca2cbbc32`) played episode 1 of *少夫人来自东北3* after an offline cold start. After a paused seek to 1:29, screenshots matched the source at 89.0 and 95.0 seconds. After exiting and cold-starting offline again, screenshots matched 101.6 and 113.6 seconds. Both runs resumed after rewinding to the start and held no active decoder seven seconds after leaving the player.

To check the short drama channel alone, launch a fresh installation on a dedicated emulator. With `adb`, `curl`, `ffmpeg` and `ffprobe` on `PATH`, run `cargo run --locked --manifest-path tool/ci-rs/Cargo.toml --features android-offline -- android-offline hongguo`. Use `comic` for the animation channel or omit the channel name to check both. The first title in each selected catalog must have a verified, downloadable full episode. The check temporarily disables Wi-Fi and mobile data on the emulator.

## Home recommendations

For You and both publisher channels use up to 512 local episode records. Each channel limits the candidate pool while retaining viewing evidence from other channels. Actual watch time decays with a 21-day half-life. Candidates share genres and title bigrams with watched titles. Chart-weighted sampling supplies a cold start. A manual refresh reranks the active channel, including when the latest chart request fails. [Ranking inputs](../lib/library.dart) · [Affinity weights](../rust/src/api/library.rs)

After the last episode, playback checks for the next season’s premiere. Bundled records carry series identifiers. Online records can match on the complete normalized title and consecutive season numbers. Native clients can look up the full title and load the next season’s episodes on demand. Reopening a completed finale also checks for the following season. After the series ends, autoplay samples similar titles by genre and title overlap, recycling older selections once the related pool is exhausted. A published gap within a season leaves the episode picker available. [Season identity](../lib/season_identity.dart) · [Related titles](../lib/related_titles.dart)

Eight seconds without playhead or buffer progress triggers a source reopen. Transient open errors, unexpected interruptions and stalls share two automatic attempts per selection, delayed by one and two seconds. Recovery retains the episode, position and playback rate. Leaving, switching episodes or backgrounding the player cancels a scheduled retry. The local `playbackRate` preference defaults to 1× on older installs and when invalid. [Player recovery](../lib/playback.dart) · [Stall detection](../lib/playback_stall.dart)

On Windows, the following live regression opens each season finale of *纨绔世子，我的目标是娶公主* and seeks to three seconds before the end. It waits for the player’s completion event and checks decoding and playback speed on the season-two premiere and the subsequent recommended title. The test needs an available index and media origin.

```powershell
flutter test -d windows --dart-define=SABLEEN_VERIFY_LIVE_SEASONS=true '--name=Live Hongguo index resolves consecutive seasons' integration_test/playback_test.dart
```

## Startup recommendations and playback handoff

A cold launch opens a playback loading screen. A valid handoff takes precedence and opens its episode at the shared position. Startup and the play-recommendations button rank first published episodes locally. Available full episodes come first, followed by titles with only public previews. Within each group, series you have not watched recently and animated dramas get priority. Actual watch time, watch fraction, recency, and favorites guide genre matching. Cached charts break ties. Brief exposures reduce repeat priority. The catalog’s For You filter uses its existing ranking. [Startup selection](../lib/startup_recommendations.dart)

Swipe up or use the switch-title button during loading or in the first ten seconds of a full episode to open another title. The recommendation pass groups seasons of the same series, then returns to normal episode navigation when the pass ends. Stay to continue in release order. Browser autoplay starts muted until the viewer enables sound. Titles with only public previews play the available clip.

Use the share icon on the player to show a QR code or copy a resume link. Switch to Receive in the panel or open handoff from the catalog to scan, enter, or paste a link. The QR code and link carry a versioned record with the exact edition, episode, playback position and duration. The receiver validates the record and resolves the episode from its own sources. An unavailable episode leaves the current session open.

| Platform | Receiving and sharing |
| --- | --- |
| Android | Camera scanning and NFC reception are available on supported devices. Sending over NFC requires HCE. Start NFC on each device and bring their backs together. |
| iOS | Scan a QR code or receive from an Android sender using Core NFC. Share from iPhone using a QR code or link. The iOS provisioning profile needs the Runner's TAG reader entitlement. |
| macOS and Web | Scan with a camera and permission. Browser scanning requires HTTPS or a loopback address. Web-generated resume links can also open directly in the browser. |
| Windows and Linux | Display a QR code or paste a resume link. |

NFC offers the record while the sending sheet is open and the app is in the foreground. To verify proximity handoff, use an Android device with HCE and test with both Android and iPhone receivers. Check the episode and playhead on both devices. Repeat with a QR code and with an edition unavailable on the receiver. [Handoff record](../lib/playback_handoff.dart) · [Android NFC channel](../android/app/src/main/kotlin/com/blue/sableen/NfcHandoffChannel.kt) · [iOS Core NFC](../ios/Runner/HandoffNFC.swift)

The integration tests use public full episodes from the publisher to verify episode and playhead restoration, a startup swipe, and automatic episode advance. [Integration tests](../integration_test/playback_test.dart)

```powershell
flutter test --no-pub -d DEVICE --dart-define=SABLEEN_VERIFY_PUBLISHER_STREAM=true --name 'A playback handoff opens|Startup recommendations swipe' integration_test/playback_test.dart
```

## Search and playback layout

Search shows local matches first. Ranking considers title prefixes, substrings, term order, genres and synopses, with character-bigram similarity for minor typos. After a 260 ms pause the native client queries the Hongguo App keyword API through the same anonymous installation used for playback. Requests reuse the 7.2.2.32 signer, accept only branch-0 digests, and merge at most three cursor pages. The website index is used when the App request fails or returns an empty page. If it also fails, local results remain; a successful empty App answer does not raise a network warning. Results share the same catalog, episode lookup and playback path as chart entries. [Ranking](../lib/search.dart) · [App search](../rust/src/hongguo/search.rs) · [Website fallback](../rust/src/api/discovery.rs)

Concurrent searches for the same term share one request. Episode lists and cast lookups use the same approach per title. The cache holds up to 20 queries and their result IDs for 60 seconds and resets on chart refresh. The catalog normally keeps 384 recent search-only titles, retaining the current response, chart entries, favorites, history and loaded series separately. Charts load once at cold start; afterwards they refresh only from the refresh action or pull-to-refresh. Viewing history, bottom-bar tab switches and returning from the player never refresh or rerank the active feed. Covers require public HTTPS URLs. Trusted `novel-pic` images use 640-pixel-wide JPEG variants.

Native App search, episode lookup and playback share one guest installation. Concurrent first requests wait for the same registration. The client attempts to save the profile before sending the search, detail or playback request and can reuse the profile in memory if storage fails. Registration already in progress can finish and serve later requests if a search or playback lookup times out. A reset discards obsolete registration responses, and the next initialization repairs damaged stored profiles. System proxy lookups share work only for identical URIs in flight. The fixed API origin reuses up to four clients for 30 seconds, keyed by proxy and response size limit. Each client caches up to three idle HTTP/1.1 connections per host. Proxies with credentials bypass this cache. [Guest session](../lib/hongguo_session.dart) · [Network configuration](../rust/src/http.rs)

Cards prompt viewers to open a title to load its episodes when native episode lookup is available. The card shows loading in place and updates when the episode list arrives. Cards and the episode picker display source status for full episodes, on-demand streams and public previews.

`TheaterMotion` defines the Material 3 Expressive springs, panel transitions and poster path. Filled, outlined, elevated and icon buttons opt into Expressive shape and state transitions; returning to the Theater tab scrolls to the top with an emphasized decelerate curve. One animation drives the header, controls and scrim. Episode swipes settle from their release position and velocity. With reduced motion, controls and panels switch immediately, swipes still change episodes, and a static icon indicates loading. Flutter composites the poster flight and keeps the video texture mounted. [Motion parameters](../lib/theater_motion.dart) · [Episode swipes](../lib/episode_swipe.dart)

Tap the center to play or pause. Tap the surrounding area or press `C` to toggle the controls. They hide after three idle seconds during playback, and buffering and playback events do not restart the timer. Controls stay up while playback is paused, the timeline is being dragged, or a panel is open. The More menu and accessibility actions can hide them on demand. Autoplay keeps the controls hidden and waits for an open panel to close before advancing. [Playback state](../lib/playback.dart) · [Player controls](../lib/playback_chrome.dart)

Hongguo on-demand playback on Android handsets requests `mediacodec` decoding and direct `mediacodec_embed` output. During a quality change, the player sizes the video surface for the selected rendition before opening it at the current position. This prevents a first-frame resize from resetting the playhead. If audio advances without video dimensions, recovery can switch to GPU output within the existing retry budget. [Video surface](../lib/playback_window.dart) · [Stream switching](../lib/playback.dart)

On Android 12 and later, the target cadence is the video frame rate multiplied by playback speed. Eligible seamless display modes retain the resolution and start at 60 Hz. The app clears the request on pause or when leaving the foreground. Android selects the final mode. [Android display mode handling](../android/app/src/main/kotlin/com/blue/sableen/MainActivity.kt)

Compact portrait layouts place the title, episode picker and timeline in the bottom safe area. Side actions have 48 dp targets with 12 dp gaps and move into the footer when height is limited. The landscape shortcut follows the bottom edge of the video. It waits for system rotation and falls back to local rotation if the window stays in portrait. The episode picker opens in a side panel in landscape when the usable area is at least 840 dp wide and 480 dp high. A reported hinge or half-open fold keeps the player and panels within one continuous display area. [Viewport](../lib/playback_window.dart) · [Player panels](../lib/player_sheet.dart)

On mobile, Permissions and Features opens the OS app settings. Android devices with picture-in-picture support can also toggle the player shortcut and manage system authorization from that page. The system authorization status refreshes on return. [Permission settings](../lib/device_access_settings.dart)

Routine episode and quality changes reuse the player and video widget. With disk caching disabled, libmpv limits forward and backward buffers to 8 MiB and 1 MiB on mobile and 16 MiB and 4 MiB on desktop. Flutter’s image cache holds up to 32 entries and 12 MiB on mobile and 64 entries and 24 MiB on desktop. Poster decode sizes use the display width and a pixel ratio capped at 2.5. Under system memory pressure the image cache is cleared together with reconstructible cast, search and season-list caches while the catalog, favorites, history and loaded episodes remain intact. Decoded frames, textures and platform resources contribute separately to process memory. The comment overlay reuses up to 64 text layouts and interpolates media time for up to 400 ms between samples near active cues. Scrolling stops on pause, buffering and reduced motion. [Buffer limits](../lib/player_open.dart) · [Comment overlays](../lib/danmaku.dart)

The [prefetch queue](../lib/playback_prefetch.dart) follows autoplay across episodes, seasons and related titles. At 50% of the current full episode, it targets the first 30%, 20% and 10% of the next three episodes by duration. At 80% it extends those prefixes to 50%, 40% and 30%. The queue can run one source lookup alongside one media block request. After each block it checks playback progress and prioritizes missing data for the nearest episode. Playback takes ownership of the prepared session and keeps subsequent entries in order. If a source lookup is still pending, playback waits up to two seconds before opening the episode normally.

Before those stages, native clients can prepare one upward swipe target. The next recommended premiere becomes eligible after 800 ms of the intro, and the next episode in the same season after three seconds of regular playback. In addition to source lookup and indexing, warmup attempts a single 256 KiB MP4 block or one HLS segment up to 4 MiB. Warmup cannot rotate a guest device. Matching sessions transfer to the autoplay queue. A suggested premiere never changes autoplay order.

Swipes preview the destination and check the series and episode IDs on release in case the recommendation window ended during the gesture. A swipe during initial loading, an episode change or an automatic retry stops waiting for the previous lookup. After a finale, viewers can swipe to another episode as soon as the player selects the next title, even while its premiere is loading. The player releases late sessions and skips history entries for episodes that never played. Episode changes display the available poster immediately. The loading indicator appears after 200 ms. When resuming, the player shows the saved position first. Once the duration is known, the timeline enables seeking and shows the buffered range. [Playback feedback](../lib/playback_feedback.dart)

Prefetching uses no additional decoders. When the player reports a buffered range, the queue reserves about two seconds of playback at the current speed unless the rest of the episode is already buffered. Pausing, seeking and buffering suspend new block requests. Pending entries expire after five minutes. Backgrounding, switching source quality and exit release pending media. System memory pressure releases pending sessions and suspends prefetch until the episode changes. Playback from Downloads and standalone previews skip prefetching.

The [MP4 index](../rust/src/mp4.rs) maps audio and video sample times to file offsets. Native clients store 256 KiB blocks in anonymous temporary files and keep encrypted media encrypted. Publisher HLS uses complete segments based on cumulative `EXTINF` durations. The local server reads cached segments and streams the rest on demand. Each native episode has a 64 MiB temporary storage limit. Web clients use up to 32 MiB of Blob data per MP4 when CORS exposes byte ranges. The page’s service worker reads the remaining range. Cache misses and preparation failures fall back to ordinary playback. [Native implementation](../lib/playback_prefetch_native.dart) · [Web implementation](../lib/playback_prefetch_web.dart)

Rust writes shared response bytes directly to temporary storage and releases the corresponding memory cache entry after the write. Media block reads that receive HTTP 302 without `Retry-After` retry at most twice, after delays of 150 ms and 450 ms. Each attempt keeps the original address, byte range and any `If-Match` condition. Initial probes skip these retries. The local HLS server checks the loopback host, port and random session path and rejects requests with query parameters.

With `SABLEEN_VERIFY_PREFETCH` enabled, the `Hongguo reuses` integration test checks warmup, autoplay, manual swiping and session cleanup under memory pressure. Timing starts at the previous episode’s completion event or gesture release. It ends when the target session has a positive video width and playhead position and has finished buffering. The test samples every 80 ms, so results include sampling delay.

In two Windows x64 debug runs of *搭讪之王*, autoplay to episode 2 took 324 ms and 524 ms. Swiping to episode 3 took 398 ms and 494 ms, respectively. Both transitions reused prefetched sessions with `d3d11va-copy` decoding. These timings apply only to these two desktop runs.

### Android prefetch measurements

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

The native player reads compatible muxed MP4 directly. Playback lookup skips ByteVC2 and continues looking for compatible renditions. An available public preview can play when the episode has no compatible full-length rendition. Duration is playback metadata, and the App lookup file size limit is 512 MiB. The offline catalog maintenance tool converts ByteVC2 sources. [Rendition selection](../rust/src/hongguo/playback.rs) · [Preview fallback](../lib/native_stream.dart)

Native episode lookup checks the website’s `vid_list` against the structured episode count for the same series. When the public list is missing, contains opaque aliases or fails validation, the client requests signed App detail through the guest session. The App response must identify the requested series and provide the declared number of episodes with unique IDs and consecutive indices. Disabled entries retain their place in the published order. Independently verified full episodes remain available. An empty response body gets one immediate retry on the same session. [Website detail parser](../rust/src/api/discovery.rs) · [App episode validation](../rust/src/hongguo/api.rs)

Playback lookup calls the `video_tab` GET endpoint with the 7.4.3.32 player query layout: the query field order and encoding participate in the signature, `x-argus` and `x-ladon` are generated by the Rust player-only signer, and requests carry `x-khronos`, `x-ss-req-ticket`, `sdk-version`, `passport-sdk-version` and the matching player headers. It tries `api5-normal-sinfonlineb`, `api5-normal-hl` and `api5-normal-lf` in order, and reads `data.video_model_data[episode ID].video_model`. Successful raw models are cached in Rust memory for 180 seconds (at most 64 episodes), and the working host is remembered per guest installation for 600 seconds. HTTP 301/302/303/307/308 redirects are followed only to HTTPS hosts under `fqnovel.com` or `snssdk.com`, up to four times. A guest registered within the last 15 seconds retries once after 1.5 seconds when all three hosts return an empty body, before entering cooldown. An empty body or missing model on one host moves to the next host; the 60-second cooldown is opened for the current guest after all three hosts return an empty body. H.264 is preferred over HEVC at the same quality, ByteVC2 remains skipped, and JSON-escaped media URLs are cleaned. An unrecoverable media-session startup error clears that episode's cache so the next retry resolves a fresh model. Guest registration, App search and episode detail share process-wide cooldowns. The playback cooldown is scoped to the guest installation, so a rotated device is not blocked by the previous device's state. HTTP 429 and guest-session rejections start a cooldown. A longer `Retry-After` takes precedence. An empty App search body and two consecutive empty detail bodies also trigger cooldowns. When playback lookup returns `EMPTY_RESPONSE`, `RATE_LIMIT_COOLDOWN` or a guest-session rejection (`110001`, `263175` or `263176`), the client registers a fresh anonymous guest and retries the current episode once, throttled to one rotation every 30 seconds. Rotation or retry failures preserve the original error for fallback. Verified full episodes, offline files and public previews remain available. A same-episode fallback is labeled as a preview and preserves full-episode progress. Content keys stay in Rust memory, and the local CENC proxy serves byte ranges over `127.0.0.1`. [Cooldown handling](../rust/src/hongguo/cooldown.rs) · [Device rotation](../lib/hongguo_device_rotation.dart) · [Native source preparation](../lib/native_stream.dart)

Quality labels use the shorter video dimension and show the full pixel dimensions alongside it. Only renditions available for the current episode appear. A single source displays its dimensions. Manual selection requires an exact match. The original source stays active if preparation fails. Later episodes use the next lower quality when the selected one is missing, or the lowest available if all are higher. Closing the player clears this preference. [Source selection](../rust/src/hongguo/playback.rs) · [Quality picker](../lib/video_quality.dart)

While preparing encrypted media, the client can try one publisher-provided HTTPS mirror of the same rendition if the connection drops or times out, the file is unavailable, or the primary server cannot serve the requested byte range. Each source URL permits one HTTPS 302 redirect from `*.qznovelvod.com` to `*.bdcgslb.com`. The client ignores other redirect targets. Each new address gets a separate system proxy lookup and a single-use token within the same 30-second deadline. HTTP 403, 429 and errors with `Retry-After` stop the handoff. Once open, a session reads from a single address. [Request handling](../rust/src/http.rs) · [Session management](../rust/src/hongguo/api.rs)

On the PLK110, `adb shell dumpsys media.resource_manager` reported `c2.qti.hevc.decoder` for all five sizes of *宝鼎少年传* episode 1 (1920×1080, 1280×720, 960×540, 854×480 and 640×360). Build 2006 with `nextjson` 0.1.6 stayed paused at 1:51 through every change and carried 360P over to episode 2. The process held no active decoder 7 seconds after exit. After an app restart, episode 2 opened at 1080P and retained the 1.5× playback speed.

On the same emulator, build `6f591c6ca2cbbc32` stayed paused at 0:38 throughout a switch from 1080P to 720P, 540P, 480P and 360P in episode 1 of *搭讪之王*. The dimensions reported by `c2.goldfish.hevc.decoder` matched the quality picker. Episode 2 opened at 360P. The process held no active decoder 7 seconds after exit. On the earlier universal build `d86ad7b91023dfc2`, a failed first switch to 480P preserved the paused 540P stream at 0:16. Selecting 480P again succeeded.

The native regression uses the first two episodes of *搭讪之王*, starting with `7706112726304558105`. It pauses at 12 seconds and switches to 720P, 540P and 360P in sequence. After resuming, it checks playback during a failed switch, a successful change to 480P, revocation of the previous session and the next episode’s quality. The mirror test selects a rendition the publisher currently offers, routes its primary request through a closed local proxy port, and checks same-rendition fallback and session cleanup. Keep the app in the foreground. The tested renditions and mirror must be available online. To test Android, replace `windows` with a device ID from `flutter devices`.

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

Run the Chrome checks from the project root. The script loads the release build and uses the Theater button when the startup player appears. The consecutive search check waits for the editor to restore its text and verifies both queries against fixed chart and search responses. The offline check waits for service worker activation independently of animation frames and reports registration and cache state on timeout. The Android smoke test uses system Back to leave the startup player, then checks the catalog channels. [Chrome checks](../tool/ci/web.cjs) · [Android checks](../tool/ci-rs/src/android.rs)

```sh
npm ci --prefix tool/ci --ignore-scripts
SABLEEN_VERIFY_PLAYBACK=false node tool/ci/web.cjs build/web
```

In the same shell, check public preview decoding in both channels, single-resolution labels, playback speed across titles and picture-in-picture when supported.

```sh
SABLEEN_VERIFY_PLAYBACK=false SABLEEN_VERIFY_PREVIEWS=true node tool/ci/web.cjs build/web
```

When the publisher audit is disabled, the Web workflow generates portrait and landscape clips in a temporary copy of the unpacked release and recomputes the offline asset digests. At 51% and 81% of episode 1, Chrome checks that the byte ranges for the next three episodes grow without gaps or overlaps. On autoplay it checks that the next request for episode 2 starts at the end of the cached prefix. The test also covers swiping in both directions, episode selection, quality changes while paused, resume, download SHA-256 and decoded dimensions after reopening offline. The test removes the temporary copy on exit. To run it locally, put `sableen-ci` and FFmpeg with `libx264` and AAC support on `PATH`. Full-episode verification still requires a verified publisher feed. [Test media](../tool/ci/web-playback.cjs) · [Chrome checks](../tool/ci/web.cjs)

```sh
node tool/ci/web-playback.cjs build/web
```

### Local Web server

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

To exercise every available full episode in the native player, run the command below. It opens each episode from the application's catalog and checks duration and video output. For the current catalog, each episode must play through 12 seconds. The test log includes the result for each episode.

```sh
flutter test --no-pub --dart-define=SABLEEN_VERIFY_ALL_FULL_MEDIA=true --name="Each available full episode plays in the theater" integration_test/playback_test.dart -d DEVICE
```

## Stable releases

The default targets are Windows, Linux, Android and Web. To include iOS and macOS, run `Stable build and release` manually in GitHub Actions and select `Build and test iOS and macOS` (`build_apple`). When enabled, both Apple checks must pass before publication.

Pull requests run quality checks, platform builds, and smoke tests. A push or manual run on `main` can publish the version in `pubspec.yaml` after those checks, APK signing, and package digest verification pass. Set the repository secrets `ANDROID_RELEASE_KEYSTORE` and `ANDROID_RELEASE_PASSWORD` and the repository variable `ANDROID_RELEASE_CERT_SHA256`. The release key alias is `sableen`. The publisher verifies the uploaded draft assets against `SHA256SUMS` before publishing and attaches build provenance. [Release workflow](../.github/workflows/stable.yml) · [Rust release tooling](../tool/ci-rs/src/release.rs)

Configure `SABLEEN_REQUIRE_FULL_SOURCE_AUDIT=true` or `SABLEEN_PUBLISHER_FEED` in repository variables to require the full publisher audit before publication. It checks season coverage and measures batches of up to 200 episodes against the same feed digest. Failed audits block release. See `source-plan` and `source-measurements-*` for diagnostics. The standard workflow tests the application and bundled media with the CENC fixture. The source audit additionally verifies authorized full-duration media, its renditions, and the corresponding online and offline playback. [Source audit](../tool/ci/check_streams.py)
