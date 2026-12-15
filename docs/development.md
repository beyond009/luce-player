# Development notes

For people working on Luce's code. To build and use the player, see the [README](../README.md).

## Setup

```sh
brew install xcodegen meson ninja cargo-c pkg-config
curl https://sh.rustup.rs -sSf | sh     # Rust, for libdovi (skip if cargo already works)
App/build.sh                            # Release build; the first run also runs scripts/build_deps.sh
cd App && xcodegen generate && open Luce.xcodeproj   # to work in Xcode
```

- `Luce.xcodeproj` is generated from `App/project.yml`. It is not version-controlled.
- **Dependencies:** `scripts/build_deps.sh` builds FFmpeg 9.1 (LGPL, demux + decode, libavfilter with only bwdif and the graph plumbing), dav1d, libass (CoreText, no fontconfig), FreeType, HarfBuzz, FriBidi and libdovi into `deps/prefix`.
  - It targets macOS 14, and every install name is `@rpath/…`.
  - `scripts/build_deps.sh ffmpeg` rebuilds just one library.
  - Set `PROXY=http://host:port` to download through a proxy.
- **Embedding:** the Xcode build phase runs `scripts/embed_deps.sh`, which copies the libraries into `Luce.app/Contents/Frameworks` and signs them ad hoc.
- **TMDB:** the built-in token lives in `App/Luce/Support/TMDBKey.swift`, which is git-ignored. `App/build.sh` creates it from `TMDBKey.example.swift.txt` when it is missing. With an empty token, TMDB stays off until the user enters one in Settings → Library.

## Code layout

| File | What it does |
|---|---|
| `Engine/Demuxer.swift` | FFmpeg demuxing, choosing the decode path, building the system format description (HDR / Dolby Vision signalling), Annex-B (TS/M2TS) conversion, live P7 → 8.1 conversion, pairing a separate enhancement-layer stream (UHD Blu-ray) with the base layer |
| `Engine/BluRay.swift` | Blu-ray folders: MPLS parsing, main-title choice, concat list for multi-clip titles, stream languages |
| `Engine/HDRMetadata.swift` | HDR10 static metadata read from the bitstream (HEVC / H.264 SEI, AV1 metadata OBUs) when the container has none |
| `Engine/SoftwareVideoDecoder.swift` | Software fallback: FFmpeg / dav1d → NV12/P010 → system display layer, with colour and HDR info still attached |
| `Engine/AudioDecoder.swift` | AC3/EAC3 passthrough, or FFmpeg decoding to multichannel PCM |
| `Engine/SubtitleDecoder.swift`, `AssRenderer.swift` | Text and bitmap subtitles; ASS via libass |
| `Engine/PlaybackEngine.swift` | Reader thread and read-ahead buffer, feeding, sync, stalls and buffering, reconnecting, seeking, track switching |
| `Engine/DoviMapper.swift` | Dolby Vision P5 → HDR10 RGB for stills (RPU reshaping + IPT → BT.2020), and the per-frame RPU log the demuxer keeps for it |
| `Engine/DoviGPU.swift` | The same P5 conversion per frame in a Metal compute kernel, for the software path (output: BT.2020 PQ P010) |
| `Engine/NetSource.swift` | Network address parsing, FFmpeg network options, interruptible I/O, SMB mounting |
| `Library/` | Library: `NameParser` (film/episode names), `SQLite` + `LibraryStore`, `LibraryScanner`, `Thumbnailer`, `TMDB`, `MediaServer` (Jellyfin/Emby), `NetworkShares` (SMB servers found by Bonjour), SwiftUI views |
| `UI/` | Player window, controls, menus, settings (`Prefs.swift` holds the keys), Now Playing, resume, migration from the old HDRPlayer name |

Library data lives in `~/Library/Application Support/Luce/library.sqlite`, with covers in `thumbs/`.

## Decode paths

| Format | Path |
|---|---|
| H.264 (8-bit), HEVC, AV1 (M3+) | System hardware decoding (MP4/MKV and TS/M2TS) |
| H.264 10-bit, VP9, MPEG-2, VC-1, WMV, AV1 on M1/M2, … | FFmpeg software decoding → system display layer |

Things macOS insists on:
- **Profile 5:** the format description must use `dvh1` plus a `dvcC` box, with no colour tags. Tagged `hvc1`, it decodes as SDR with teal colours, and `hev1` is refused outright.
- **Untagged colour:** files with no colour information are treated as BT.709 (HD) or BT.601 (SD).
- **Seek timing:** right after `AVSampleBufferRenderSynchronizer.setRate(_:time:)`, `currentTime()` still returns the old time for a moment. The engine therefore reports the seek target instead.
- **Full-screen pacing:** after enqueueing each video frame, promise the renderer a lower bound for upcoming presentation times (`expectMinimumUpcomingSampleBufferPresentationTime`, macOS 14.4+; the frame's DTS for compressed frames). Without it, `AVSampleBufferDisplayLayer` stutters in full screen while AVPlayer is smooth: a minimal test app showed this with no Luce code involved. Reset the promise on every flush.
- **MKV timestamps:** they have millisecond precision. Video timestamps are snapped to the exact frame grid (e.g. 1001/24000 s), and decoded audio is laid out sample-contiguously, re-syncing only on jumps over 40 ms.
- **Network reads:** a command such as a seek interrupts a network read only after it has been blocked for 0.5 s. Aborting at once corrupts the Matroska demuxer's state.

## Server quirks (Jellyfin / Emby)

- **Auth:** Jellyfin 10.11+ accepts only the `Authorization` header with `ApiKey`. Emby accepts only `api_key`.
- **Media sources:** Emby's media source ID differs from the item ID, so the default stream URL carries no `MediaSourceId`. When an item has more than one version (Jellyfin groups `Film - 2160p.mkv` and `Film - 1080p.mkv`), the detail page shows a version menu; the chosen source's ID is added to the stream URL and to the playback reports, and it is kept for the session. `LUCE_TEST_VERSION=n` with `--library-play` plays the n-th version.
- **Resume points:** servers don't keep resume points for items shorter than 5 minutes (`MinResumeDurationSeconds`).
- **Credentials:** only the access token is stored, never the password. It is kept in the login keychain (service "Luce Media Server", `Library/Keychain.swift`); the folder row in the library database holds the rest of the account. Libraries from before 0.1.5 had the token in the database and are moved on first load. Test runs with `LUCE_LIBRARY_DIR` use the service "Luce Media Server (test)". A token written by an earlier build can only be read or replaced after a keychain prompt, so clear the test items before testing a new build: `while security delete-generic-password -s "Luce Media Server (test)" >/dev/null 2>&1; do :; done`.

## UI language

- **Which language shows:** the UI follows the system language. Simplified and Traditional Chinese systems get Chinese; every other system gets English.
- **Writing UI text:** Chinese is the source language. Write UI text as `String(localized: "中文…")`. SwiftUI `Text("…")` is localized automatically.
- **Translations:** they live in `App/Luce/Support/Localizable.xcstrings`. Every key needs `en`, `zh-Hans` and `zh-Hant` values.
- **Not localized:** logs, the title-parsing rules in `NameParser`, and values stored in the database or sent to servers.
- **Menus:** they are identified by `NSMenu.identifier`, not by title.
- **Testing English:** run the binary with `-AppleLanguages '(en)'`.

## Testing

- **CI:** `.github/workflows/tests.yml` runs the headless tests, a Release build and `scripts/smoke_app.sh` (nine samples played in the built app) on every push to `main` and on pull requests. It builds once on the newest macOS, then runs the same test binaries and app on macOS 15 (GitHub no longer has macOS 14 runners). The test binaries are built for macOS 14 (`-target …-apple-macos14.0`), so a newer API used without an availability check fails to compile. Dependencies and generated media are cached. Cases that need real-world samples are skipped there.
- **Before pushing:** `git config core.hooksPath scripts/hooks` (once per clone) makes `git push` run the headless tests first when the push touches `App/`. `git push --no-verify` skips it.

Test media is generated, never committed (`testsuite/` is git-ignored):

```sh
python3 scripts/gen_testsuite.py        # HDR / DV test patterns; `import` cuts clips from real samples
scripts/make_formats.sh                 # short codec / container / subtitle samples → testsuite/formats/
scripts/make_codecs.sh                  # codec compatibility files → testsuite/codecs/
scripts/make_p7.sh                      # Profile 7 FEL/MEL files (needs MKVToolNix and dovi_tool)
scripts/make_p7_m2ts.sh                 # the same as UHD Blu-ray lays them out: base and enhancement layer in two PIDs of one M2TS
scripts/make_demo_clip.py SRC.exr OUT   # real-content HDR10 + DV 8.1 clip from a CC0 HDRI (README screenshot; see the script header)
scripts/make_library_fixture.sh         # a fake library with real-world file names (APFS clones)
scripts/make_bluray_fixture.py          # a small BDMV folder (two-clip main title, decoy playlists) → testsuite/bluray/; --dv: a two-clip Profile 7 disc
```

Command-line flags for scripted runs:

| Flag | Effect |
|---|---|
| `--seconds N` | Quit after N seconds |
| `--info` | Show the info panel and print it on exit |
| `--do action@sec` | Trigger a menu action at that time, e.g. `--do nextChapter@2`. Input without a menu item has test actions: `testScrollUp`, `testScrollDown`, `testScrollRight`, `testPinch`, `testHoverPreview`, `testBlockMain` (3 s main-thread stall for the hang watch), `testSettingsAudio` (Settings on the Audio & Subtitles page) |
| `--sw` | Force software decoding |
| `--audio N`, `--sub N`, `--sub2 N` | Pick the N-th audio track, subtitle track, or second subtitle (N-th entry of the subtitle menu, external files included); 0 turns it off |
| `-screenshotFolder DIR` | Save screenshots there (any setting can be overridden this way), e.g. with `--do takeScreenshot@3` |
| `-updateFeedURL URL` | Read releases from another URL (a local JSON file served over HTTP) instead of the GitHub API; `--do checkForUpdates@1` runs a manual check |
| `--library-section movies\|shows\|all` | Open the library on that section |
| `--library-open NAME` | Open an item's detail page |
| `--library-rematch NAME`, `--library-rematch-apply "NAME=query[@year]"` | Test manual TMDB matching |
| `--library-play jellyfin:NAME` | Play a server item |

The environment variable `LUCE_LIBRARY_DIR` points the library at a temporary directory, so test runs never touch your real one.

| Script | What it checks |
|---|---|
| `App/Tests/run.sh` | Headless tests, no window: file-name parser, and the engine against FFmpeg (decode path choice, seeking, audio, subtitles, Dolby Vision signalling, software fallback, volume gain, scroll rules, scrub previews, proxy settings, Blu-ray folders, files left open), plus seeded fuzzing of every parser of outside data (MPLS, SEI / AV1 metadata, NAL splitting, parameter sets, Dolby Vision RPUs, subtitle markup, typed addresses) |
| `App/Tests/run.sh --asan` | The same under the address sanitizer. `LUCE_FUZZ_SCALE=20` and `LUCE_FUZZ_SEED=n` make the fuzzing longer or different |
| `scripts/tsan_run.sh` | Builds Luce with the thread sanitizer and drives it through scripted sessions (seeks, frame steps, speed, track switches, second subtitle, damaged input); data races land in the session logs. `ONLY=name … --no-build` reruns one session |
| `scripts/soak.sh [minutes]` | Long playback (a looped Dolby Vision clip, with seeks) and then about 30 files in a row, sampling memory footprint, open files and threads every 10 s; fails on steady growth. `APP=…` picks the build |
| `scripts/corrupt_test.sh` | Plays the damaged files from `scripts/make_corrupt.py` with a seek during playback; reports crashes, hangs and spinning |
| `scripts/regress.sh` | Runtime cases: codecs, Dolby Vision, subtitles, aspect ratio, PiP, auto-advance |
| `scripts/format_sweep.sh` | Plays every format sample, saving a screenshot, the info panel and CPU |
| `scripts/library_test.sh` | Library scanning end to end |
| `scripts/media_servers.sh fetch\|up\|down\|clean`, `server_test.sh`, `server_userdata.sh` | Local Jellyfin and Emby test servers (user `test` / `test`) and the library's server source |
| `scripts/http_test_server.py`, `net_outage_test.sh`, `net_error_test.sh` | HTTP Range, rate limits, disconnects, auth, stalls and errors |
| `scripts/power_bench.sh` | Whole-system power against other players. Run it with the Mac otherwise idle |
| `scripts/hdrcap.swift` | HDR brightness of one window, in linear values (1.0 = SDR white). Build with `swiftc -O scripts/hdrcap.swift -o /tmp/hdrcap`, run `/tmp/hdrcap <window id>`. Used for [HDR brightness](performance.md#hdr-brightness) |

The scripts start their own Luce process and stop only that one, so a Luce you are watching keeps playing. Screenshots are window captures only.

The screenshot scripts use `scripts/winid`. Build it with `swiftc -O scripts/winid.swift -o scripts/winid`. If a capture comes out black, the display is asleep: run `caffeinate -u -t 3` first.

`scripts/make_icon.swift` draws the app icon into `App/Luce/Support/Assets.xcassets`.

## Patched dependencies

`scripts/build_deps.sh` applies `scripts/patches/<name>-<version>.patch` when it unpacks a dependency. The patch's checksum is part of the build directory and stamp names, so a changed patch rebuilds that dependency on the next run.

- **libdovi** (`dovi_tool-2.3.4.patch`): a panic inside the library used to abort the whole app (it was built with `-Cpanic=abort`), and a damaged RPU could reach `unreachable!()` / `unimplemented!()`. The patch makes those cases parse errors and runs every C entry point Luce uses under `catch_unwind`. Found by the fuzz cases.

## Releasing

```sh
scripts/release.sh 0.1.5 notes.md --dry-run   # build, check and package only; changes nothing
PROXY=http://host:port scripts/release.sh 0.1.5 notes.md
scripts/release.sh 1.0.0 notes.md --final      # a regular release (Latest) instead of a pre-release
```

The script checks that `main` is clean and pushed, bumps the version in `App/project.yml` (a "Luce 0.1.5" commit), builds in a clean clone under `/tmp/luce-release-<version>` with the git-ignored TMDB key copied in, checks the version and that every linked library is embedded, makes the DMG (with `scripts/release/cant-open.txt`), plays a Dolby Vision 8.1 clip from the mounted DMG, publishes a GitHub pre-release with the DMG and the unchanged FFmpeg and FriBidi sources, and points the Homebrew cask (`Casks/luce.rb` in [beyond009/homebrew-tap](https://github.com/beyond009/homebrew-tap)) at the new DMG. Write the notes in both languages, in neutral technical wording, like the earlier releases.

**Cadence:** a release about every two weeks, collecting what has landed on `main` and been checked in the real app. A fix for a crash, a file that no longer opens or wrong colours can go out sooner, on its own. After a release, redeploy the website so that its download button points at the new DMG.

## Known limitations

- The software path ignores HDR10+ dynamic metadata and Dolby Vision. It uses HDR10 static metadata only.
- **UHD Blu-ray Dolby Vision:** the enhancement layer is its own stream (PID 0x1015), with no Dolby Vision descriptor. With two or more HEVC streams, the one whose first packet holds a Profile 7 RPU is the enhancement layer and the largest other one is the picture (FFmpeg may rank the 1080p enhancement layer first). Its RPUs are converted to 8.1 and appended to the base-layer frame with the same presentation time. After a seek, the keyframe's own RPU may lie before where reading started; it then gets the next frame's. The software path plays the HDR10 base layer.
- **Blu-ray folders:** only the main title plays (`Engine/BluRay.swift`); no menus, angles, playlist chapters or encrypted discs. The scanner turns each `BDMV` folder into one item at the folder above it. `.iso` images are mounted with `hdiutil` (`Engine/DiscImage.swift`) under `$TMPDIR/LuceDiscImages/<pid>`, or used where they are if the user already mounted them, shared by every demuxer that opens them and detached a few seconds after the last one closes; mounts left by a crash are detached at the next launch. Images without a Blu-ray get `probe_error = 'not-video'` and are hidden.
- TrueHD and DTS:X object audio is decoded to the channel bed.
- **Library refresh:** while the library window is open, local folders are watched with FSEvents, and mounted network shares and media servers are rescanned every 15 minutes (`Library/LibraryWatcher.swift`). A share that is not mounted is not remounted by the timer. With the window closed nothing is watched; opening it rescans everything.
- **Jellyfin / Emby:**
  - There is no Quick Connect.
- **Network:**
  - Embedded subtitles are not back-filled after a seek.
  - The address history and resume positions keep network addresses without their passwords, so a password-protected address from the history needs the password typed again.
