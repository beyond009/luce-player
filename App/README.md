# Luce (macOS)

Open-source HDR / Dolby Vision player. FFmpeg demuxes; the system handles hardware decoding, HDR and Dolby Vision.
Technical background and test results are in `../proto/README.md` and `../docs/round1-results.md`.

## Build
    brew install xcodegen meson ninja cargo-c pkg-config
    curl https://sh.rustup.rs -sSf | sh    # Rust, for libdovi (skip if `cargo` already works)
    ./build.sh                 # Release build; the first run also builds FFmpeg & co. (scripts/build_deps.sh → ../deps/prefix)
    open build/Build/Products/Release/Luce.app

Homebrew's ffmpeg / dovi_tool are no longer used: the app links its own LGPL FFmpeg build, bundled into Contents/Frameworks (see ../docs/bundling.md).

For development, run `xcodegen generate` and open `Luce.xcodeproj` (it is generated, not version-controlled).
Requirements: macOS 14+, Apple Silicon.

## Using it
- Open a file with ⌘O, by dragging it into the window or onto the Dock icon, or with Finder's "Open With".
- Each file's playback position is remembered and resumes on reopen (not saved in the first 10 s or the last 30 s).
- Subtitle files next to the video whose name starts with the video's name (`movie.srt`, `movie.chs.ass`…) load automatically and take priority. You can also drag a subtitle file into the window or use "Load Subtitle File… (加载字幕文件…)". Non-UTF-8 text subtitles are read as GB18030.
- When a file ends, the next video in the same folder plays (sorted by file name). Speed and volume carry over to the next file.
- At speeds other than 1×, AC3/EAC3 switch from passthrough to decoded PCM (compressed audio cannot change speed); pitch stays the same.

### Audio, picture and window
- Audio-only files (mp3 / flac / m4a / wav…) play with their embedded cover art (or a music-note icon); the folder playlist then lists the other audio files.
- Non-square pixels (DVD 32:27, HDV 1440×1080) and rotation metadata (phone videos) are applied automatically.
- View (显示) menu: Aspect Ratio (画面比例: Auto / 16:9 / 4:3 / 1.85 / 2.35 / Crop to Fill Window, `R` cycles; resets per file), Picture in Picture (画中画) ⌥⌘P, Keep on Top (窗口置顶) ⌥⌘T (remembered).
- Audio & Subtitles (音频和字幕) → Sound Output (声音输出): pick the output device (remembered; falls back to the system device while it is unplugged).
- Control bar (two rows): progress bar with buffered range (network), chapter gaps and a hover time bubble (UI/ScrubBar.swift); click the total time to show remaining time (remembered); volume slider / mute, ±10 s, PiP and full-screen buttons. The title appears top-centre with the controls.
- App icon: drawn by scripts/make_icon.swift into Luce/Support/Assets.xcassets (re-run it after changing the design).
- Code: UI/PlayerExtras.swift.
- Start screen (no file open) lists up to 5 recently played local files with their progress; click to resume (UI/RecentList.swift). Hidden when the window is too short.
- Settings window (Luce → Settings… / 设置… ⌘,; UI/SettingsWindowController.swift, keys in UI/Prefs.swift):
  - Play (播放): resume from last position, auto-play next, skip step 5/10/15/30 s (arrow keys, control-bar buttons, menu titles and media keys follow it), keep window on top.
  - Audio & Subtitles (音频和字幕): preferred audio / subtitle language (Chinese, Simplified/Traditional told apart by track title, Cantonese, English, Japanese…; subtitles can also be "off"), output device. Applies from the next file opened.
  - Library (片库): TMDB token (replaces the old app-menu item). Subtitle style (size, colour, look, position) is on the Audio & Subtitles page too (UI/SubtitleStyle.swift).
- Media keys and Now Playing (UI/NowPlaying.swift): Control Center / menu bar show title, artist, album, cover (or the app icon) and progress; keyboard play/pause, next/previous, headphone buttons, ±10 s skip and dragging the system progress bar all control the player. "Previous" more than 5 s into a file restarts it first. Titles come from file tags (Demuxer.tags; for audio-only files also from the audio stream) or the file name.

### Network playback
- **⇧⌘O "Open Network Address… (打开网络地址…)"** opens http/https/ftp/rtsp/rtmp direct links and `smb://server/share/path`. The box is prefilled from the clipboard and keeps a history. You can also ⌘V a URL into the window or drag a link from a browser.
- http(s) sites that need a login: `http://user:password@host/…`. For smb, the system login dialog appears (it can save to the Keychain). The share is mounted like Finder's "Connect to Server" and then played as a local file, so folder playback and external subtitles keep working.
- Network sources (including files on a mounted network drive) read up to 60 s / 400 MB ahead. Playback starts once 1.5 s is buffered. After a stall it waits for 5 s before continuing. The overlay shows "Buffering xx% (缓冲中 xx%)" and the speed. The I panel shows read-ahead, read speed and stall count.
- Dropped connections reconnect automatically from where they broke off. If the server gives no data for 60 s, the player stops and says so; press Space or seek to reconnect.
- Resume works for network addresses too (keyed by the full address). Streams with unknown duration (live) cannot seek, and the time bar shows "Live (直播)".
- Test tools: `scripts/http_test_server.py` (Range, rate limits, timed disconnects, stalls, Basic auth), `scripts/net_outage_test.sh` (outage → give-up → reconnect), `scripts/net_error_test.sh` (404 / 401 / connection refused / timeout).

| Key | Action |
|---|---|
| Space | Play / pause |
| ← → | Back / forward 10 s (with ⇧: 1 minute) |
| ↑ ↓ | Volume |
| A / S | Cycle audio track / subtitles |
| F, double-click | Full screen (Esc to exit) |
| I | Video info panel |
| N / P | Next / previous file in the folder |
| Page Down / Page Up | Next / previous chapter (Page Up within 3 s of a chapter start goes to the previous chapter) |
| ] / [ / \\ | Faster / slower / normal speed (0.5–2×) |
| = / - | Audio delay ±0.05 s |
| X / Z | Subtitle delay ±0.1 s |
| L | A-B loop: set A, set B (loop starts), cancel |
| . / , | Pause and step one frame forward / back |

Testing: `--do action@seconds` triggers a menu action at that time, e.g. `--do nextChapter@2 --do speedUp@3`. Test files are in `testsuite/features/`.

## Media library
The library window (⌘L, shown at launch when no file is opened): add folders (local disks, external drives or mounted SMB shares; an SMB folder is remounted automatically next time). Files are grouped into movies and TV shows by filename and folder (`Name.2019.2160p…`, `S01E02`, `第01集`, `Season 1/`, `[Group] Name - 01`); samples, trailers and extras are skipped. The home page has Continue Watching (继续观看) and Recently Added (最近添加); right-click marks an item watched/unwatched. Watch progress comes from the player (finished = within the last 30 s or past 95%).
TMDB: after each scan, local films and shows that haven't been matched are looked up on TMDB, in the UI language (zh-CN for a Chinese UI, en-US otherwise; switching language refetches matched items by their TMDB ID): title, year, backdrop as the cover, overview, and per-episode titles and stills. One search per film / per show; mixed Chinese+English names are also tried as separate parts; a result whose year is more than 1 off and whose title differs is rejected (better unmatched than wrong). Unmatched items are not retried until the token changes (Settings → Library → Set TMDB Token…, empty = built-in). If a TMDB image can't be downloaded the frame grab is shown. Requests go to `api.tmdb.org` (reachable directly from mainland China, unlike `api.themoviedb.org`); images: see above. Server items are not matched (the server does its own). The built-in token lives in `Luce/Support/TMDBKey.swift`, which is git-ignored; copy `TMDBKey.example.swift.txt` to build without it (TMDB then stays off). About panel carries the TMDB attribution.

Movies / TV Shows / server pages (电影 / 剧集) have filters (watched: Unwatched / In Progress / Watched; HDR: Dolby Vision / HDR10 / HLG / Any HDR / SDR; resolution: 4K / 1080p / Lower) and sorting (Recently Added / Title / Year / Recently Watched), remembered across launches; a show matches if any episode does. Test: `--library-section movies|shows|all`, and e.g. `-libraryHDRFilter dv -librarySort year` (argument-domain defaults, nothing saved).
Toolbar toggle: Landscape (横图, 16:9 backdrops) / Poster (海报, 2:3 posters). Episode rows show each episode's overview. When an episode ends, the next one in the library's order plays (across seasons and folders, server episodes too); N/P in the player follow the same order once the folder has none.
Images use `images.tmdb.org` first (reachable from mainland China without a proxy; `image.tmdb.org` gets its TLS connections cut there), then `image.tmdb.org`, with 12 s timeouts and up to 3 tries, 6 downloads at a time.
Click a card for its detail page (backdrop, overview, play / resume / from start, watched, file and specs), double-click to play. Rematch… (重新匹配…; detail page, show page or right-click) searches TMDB and lists results with posters to pick from; for a show all its episodes move together (episode titles/stills refetched). Unmatch (取消匹配) restores the filename title and stops automatic matching for it. Test flags: `--library-open 片名`, `--library-rematch 片名`, `--library-rematch-apply "片名=搜索词[@年份]"` (empty search term = unmatch).

Jellyfin / Emby: sidebar → Servers (服务器) → Connect to Server… (连接服务器…) (address such as `192.168.1.10:8096`; port 8096 is assumed when none is given). Films and episodes are synced into the library with the server's titles, artwork and watched state, and appear in Continue Watching / Movies / TV Shows alongside local files (each server's shows are kept separate). Playback is the original file streamed directly (`/Videos/{id}/stream?static=true`, no transcoding), so DV/HDR reach the player intact; progress is reported to the server every 10 s and finished items are marked played there. Where the server hasn't identified a file (no provider IDs) or has no episode number, the title/episode come from our own filename parser. Only the access token is kept (in the library database), never the password.
Test servers: `scripts/media_servers.sh fetch|up|down|clean` (native Jellyfin 12.4 / Emby 4.10 in /tmp/mediaservers, user test/test, the fixture library), `scripts/server_test.sh` (log in to both in a temporary library, dump items, screenshot; `--library-play jellyfin:片名` plays an item), `scripts/server_userdata.sh 片名` (watch state on the servers).
Test: `scripts/make_library_fixture.sh` (APFS clones of testsuite clips under real-world names) + `scripts/library_test.sh` (temporary database via `LUCE_LIBRARY_DIR`, so your real library is untouched).

## Decode paths
| Format | Path |
|---|---|
| H.264 (8-bit), HEVC, AV1 (M3+) | System hardware decode (MP4/MKV, and TS/M2TS) |
| H.264 10-bit, VP9, MPEG-2, VC-1, WMV, AV1 (M1/M2), etc. | FFmpeg software decode → system rendering layer |

Files with no colour information are treated as SDR (BT.709 for HD, BT.601 for SD).
Test files: `scripts/make_codecs.sh` → `testsuite/codecs/`. The `--sw` command-line flag forces software decoding, for comparison.

## UI language (Chinese / English)
- Follows the system language: Simplified and Traditional Chinese systems show Chinese; every other language shows English.
- Chinese is the source language. In code, write UI text as `String(localized: "中文…")` (SwiftUI `Text("…")` and the like are localized automatically). Translations live in `Luce/Support/Localizable.xcstrings`: every key needs `en`, `zh-Hans` and `zh-Hant` values (state translated). The development region is `en`, so a key with only `en` shows English in the Chinese UI.
- Not localized: developer logs (print/log), the title-parsing rules (NameParser), and values stored in the database or sent to servers.
- Menus are identified by `NSMenu.identifier`, not by title.
- Adding translations:
  - Edit the xcstrings in Xcode.
  - Or export, translate the xliff, and import:
    - `xcodebuild -exportLocalizations -project Luce.xcodeproj -localizationPath /tmp/loc -exportLanguage en`
    - then `xcodebuild -importLocalizations -project Luce.xcodeproj -localizationPath /tmp/loc/en.xcloc`
- `scripts/l10n_wrap.py` can bulk-wrap existing Chinese literals (`--dry --show` previews them first).
- To test English: `defaults write io.github.d0d0d9.Luce AppleLanguages '("en")'`, or run the binary with `-AppleLanguages '(en)'`.

## Code layout
- `Engine/Demuxer.swift`: FFmpeg demuxing, choosing the decode path, building the system format description (HDR / DV signalling), Annex-B (TS/M2TS) conversion, live P7 → 8.1 conversion
- `Engine/SoftwareVideoDecoder.swift`: software fallback (FFmpeg / dav1d → NV12/P010 → system rendering layer, with colour and HDR info still applied)
- `Engine/AudioDecoder.swift`: audio passthrough (AC3/EAC3) or FFmpeg decoding to multichannel PCM
- `Engine/SubtitleDecoder.swift`: text / bitmap subtitles
- `Engine/PlaybackEngine.swift`: reader thread + read-ahead buffer, feeding, sync, stall/buffering, reconnect, seeking, track switching
- `Engine/NetSource.swift`: network address parsing, FFmpeg network options, interruptible I/O, SMB mounting
- `UI/OpenURLPanel.swift`: "打开网络地址" dialog and address history
- `Library/MediaServer.swift`: Jellyfin/Emby client (login, sync, stream URL, progress reports) and `RemotePlayback` (maps the playing URL back to the server item)
- `Library/`: media library. `NameParser` (film/episode names, tests in `Tests/`), `SQLite` + `LibraryStore` (`~/Library/Application Support/Luce/library.sqlite`, covers in `thumbs/`), `LibraryScanner` (scan/incremental update, SMB remount, probing with 2 concurrent jobs), `Thumbnailer` (frame-grab covers, HDR tone-mapped), `LibraryModel`/`LibraryView` (SwiftUI), `LibraryWindowController`
- `UI/`: window, controls, menus, resume

## Current limitations
- Not signed or notarized yet: on another Mac, Gatekeeper blocks the first launch (right-click → Open).
- No deinterlacing (the bundled FFmpeg has no avfilter), no screenshot, no online subtitle search.
- The software path ignores HDR10+ dynamic metadata and Dolby Vision; it uses HDR10 static metadata only.
- In M2TS, a P7 enhancement layer in its own stream (UHD Blu-ray originals) is ignored, so the file plays as HDR10.
- TrueHD / DTS:X object audio is decoded to its channel bed.
- Jellyfin/Emby: server-side external subtitle files are not loaded (embedded ones work), a file with several versions plays the default one, no Quick Connect. The token is stored unencrypted in the library database (to move to the Keychain once the app has a stable signature). Jellyfin 10.11+ only accepts `ApiKey`, Emby only `api_key`, and Emby's media source ID differs from the item ID, so the stream URL carries no MediaSourceId.
- Library: posters and episode overviews of items matched by an older version are backfilled by TMDB id on the next scan. Dolby Vision Profile 5 files get no frame-grab cover (TMDB art covers them when matched): the system only applies DV reshaping when displaying, and VideoToolbox, AVAssetReader and AVAssetImageGenerator all decode it teal. No automatic folder watching: rescans happen when the library window opens or ↻ is clicked.
- Network: embedded subtitles are not back-filled after a seek (that would mean downloading 10 s of data again), so a line that started just before the seek point appears at the next line. The address history is stored in plain text in the app's preferences, including any password in the URL. Live streams (HLS live, IPTV) are not specially handled yet.
