# Luce

**A free, open-source video player for macOS that gets HDR and Dolby Vision right, MKV included.**

[中文说明](README.zh-CN.md) · [Formats](docs/formats.md) · [Performance](docs/performance.md) · [Comparison](docs/comparison.md) · [License](LICENSE)

Luce uses FFmpeg to open the file. The video then goes to Apple's own display pipeline (`AVSampleBufferDisplayLayer`), so macOS does the hardware decoding, HDR/EDR tone mapping and Dolby Vision processing, exactly as QuickTime does. The difference is that Luce also opens the files QuickTime won't: MKV, TS/M2TS, AVI, WebM and more.

> **Status: early (0.1).** It is used daily on an M3 Max MacBook Pro, but there is no signed release yet, so you have to build it yourself (about 10 minutes the first time).

## Why

On a Mac with an XDR display, today's free players get Dolby Vision in MKV wrong. In our side-by-side test:

| | Luce | QuickTime | Infuse | IINA 1.5.2 | VLC 3.0.24 | Elmedia 8.3 |
|---|---|---|---|---|---|---|
| Dolby Vision Profile 5 colours | ✅ | ✅ (MP4 only) | ✅ | ❌ teal | ❌ teal | ❌ teal |
| Opens MKV | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ |
| Free & open source | ✅ | — | ❌ | ✅ | ✅ | ❌ |

Profile 5 is common in streaming rips. A player that decodes it as ordinary video shows a teal cast instead of the real picture. Method and full results: [docs/comparison.md](docs/comparison.md).

Because the system does the heavy lifting, Luce is also light. Playing 4K60 Dolby Vision, it draws the same whole-system power as QuickTime. Its own process uses about 6 % of one core, against roughly 12 % for Infuse and 40 % for IINA. See [docs/performance.md](docs/performance.md).

## Features

**Picture**
- **Dolby Vision:** Profiles 5, 8.1 and 8.4. Profile 7 (UHD Blu-ray) is converted to 8.1 on the fly with libdovi, using 1–2 % CPU.
- **HDR10, HLG and HDR10+**, with the display's full EDR headroom.
- **Hardware decoding** for HEVC, H.264 and AV1 (M3 and later).
- **Software fallback** through FFmpeg: H.264 10-bit, VP9, AV1 on M1/M2 (dav1d), MPEG-2, VC-1/WMV, ProRes and more. Their HDR output is identical to the hardware path.
- **Automatic geometry:** non-square pixels (DVD, HDV) and rotated phone videos are corrected.
- **Aspect ratio override:** 16:9, 4:3, 1.85, 2.35, or crop to fill.

**Sound**
- **Multichannel PCM** up to 7.1, with the correct channel layout.
- **Passthrough:** AC3 and E-AC3 (including Atmos) go to the system as-is.
- **Decoded formats** include TrueHD, DTS, FLAC and the rest.
- **Output device:** choose one per app; it is remembered.

**Subtitles**
- **ASS / SSA** with full styling via libass.
- **SRT, WebVTT and MP4 text,** with italic and bold.
- **Bitmap subtitles:** PGS (Blu-ray) and VobSub (DVD).
- **Text subtitle styles:** size, colour, shadow/outline/box and position.
- **Drawn at SDR white,** so they never glare over an HDR picture.
- **Auto-loading:** external files next to the video load automatically, with GB18030 fallback for Chinese files.
- **Language preference:** a preferred subtitle language that tells Simplified and Traditional Chinese apart.

**Playback**
- **Resume** where you left off.
- **Seeking:** frame-accurate, including TS/M2TS. Frame step forward and back.
- **Loops and chapters:** A-B loop, chapters, speed 0.5–2× (pitch preserved).
- **Sync:** audio delay and subtitle delay.
- **Auto-advance:** plays the next file in the folder, or the next episode in the library.
- **Windows:** Picture in Picture, keep on top, full screen.
- **System integration:** media keys and Control Center *Now Playing*, with cover art.
- **Diagnostics:** press `I` for decoder path, HDR format, EDR headroom, buffer and more.

**Library** (an Infuse-style browser, ⌘L)
- **Sources:** local, external and NAS folders, plus Jellyfin and Emby servers (progress syncs back to the server).
- **TMDB metadata:** posters, overviews and episode information, in the UI language. You can rematch or unmatch items by hand.
- **Browsing:**
  - Continue Watching.
  - Filters: watched state, HDR / Dolby Vision, and resolution.
  - Sorting: recently added, title, year, or recently watched.

**Network**
- **Protocols:** http(s), ftp, rtsp, rtmp and HLS links, plus `smb://` shares (mounted through macOS, with Keychain login).
- **Buffering:** a large read-ahead buffer (up to 60 s / 400 MB) and automatic reconnection after a dropped connection.
- **Live streams** play, with no seeking.

**Interface** in English, Simplified Chinese and Traditional Chinese.

## Requirements

- An Apple silicon Mac (M1 or later). Intel Macs are not supported.
- macOS 14 Sonoma or later. Development and testing are on macOS 26.
- An HDR display (the built-in XDR, or an external HDR monitor) to see HDR. On SDR screens the system tone-maps the video down.

## Building

```sh
# 1. Tools (one time). Rust comes from https://rustup.rs
brew install xcodegen meson ninja cargo-c pkg-config
# 2. Build. The first run also builds FFmpeg and the other libraries into deps/ (about 10 min)
App/build.sh
# 3. Run
open App/build/Build/Products/Release/Luce.app
```

- `scripts/build_deps.sh` downloads FFmpeg 9.1 (LGPL build), dav1d, libass, FreeType, HarfBuzz, FriBidi and libdovi from their official sources. It checks the SHA-256 of each download and builds them for macOS 14. If you need a proxy, run it as `PROXY=http://host:port scripts/build_deps.sh`.
- `App/build.sh` generates the Xcode project with XcodeGen and builds a Release app with the libraries embedded. Homebrew is not needed at runtime.
- To work in Xcode, run `cd App && xcodegen generate` and open `Luce.xcodeproj`.

**TMDB (optional).** The library fetches posters and descriptions from [TMDB](https://www.themoviedb.org/). Get a free API read-access token and either:
- paste it into **Settings → Library**, or
- put it in `App/Luce/Support/TMDBKey.swift`, using `TMDBKey.example.swift.txt` as the template. That file is git-ignored.

Without a token the library still works, using frame grabs as covers.

## Using it

Open a file with ⌘O, by dragging it onto the window or Dock icon, or with Finder's *Open With*. Use ⇧⌘O for a network address. ⌘L opens the library.

| Key | Action |
|---|---|
| Space | Play / pause |
| ← / → | Back / forward 10 s (step is configurable); with ⇧, 1 minute |
| ↑ / ↓ | Volume |
| `.` / `,` | Step one frame forward / back |
| L | A-B loop: set A, set B, cancel |
| A / S | Cycle audio track / subtitles |
| F, double-click | Full screen |
| R | Cycle aspect ratio |
| I | Info panel |
| N / P | Next / previous file |
| Page Down / Page Up | Next / previous chapter |
| `]` / `[` / `\` | Faster / slower / normal speed |
| `=` / `-` | Audio delay ±0.05 s |
| X / Z | Subtitle delay ±0.1 s |
| ⌥⌘P / ⌥⌘T | Picture in Picture / keep on top |

Developer notes (code layout, test flags, scripts) are in [docs/development.md](docs/development.md).

## How it works

```
file / URL ─► FFmpeg demux ─┬─ HEVC · H.264 · AV1 ─────────────► VideoToolbox (hardware) ─┐
                            ├─ other video ─► FFmpeg decode ─► NV12 / P010 frames ──────┤
                            │                                                           ▼
                            │                                   AVSampleBufferDisplayLayer
                            │                                  (system HDR · EDR · Dolby Vision)
                            ├─ audio ─► passthrough or FFmpeg decode ─► AVSampleBufferAudioRenderer
                            └─ subtitles ─► libass / text / bitmap ─► SDR overlay layer
                                  video and audio share one AVSampleBufferRenderSynchronizer
```

Most of the work goes into building format descriptions that macOS accepts:
- Profile 5 must be tagged `dvh1`, with no colour tags, or the system decodes it as SDR.
- Profile 7's RPU is rewritten as 8.1, frame by frame.
- TS streams need their parameter sets converted.
- Untagged video defaults to BT.709 or BT.601.

The engine lives in [`App/Luce/Engine`](App/Luce/Engine).

## Known limitations

- **Deinterlacing:** none. The bundled FFmpeg is built without libavfilter.
- **Missing features:** no screenshots, online subtitle search, or ProRes hardware decoding yet.
- **Profile 7 FEL:** the full enhancement layer is dropped, as almost every player does.
- **Bitmap subtitles** (PGS/VobSub) cannot be resized.
- **Releases:** no signed and notarized build yet, so a self-built app works on your own Mac only.

## Testing

Test media is not in the repository. Generate it with:

```sh
python3 scripts/gen_testsuite.py   # HDR / Dolby Vision test patterns
scripts/make_formats.sh            # 36 short codec / container / subtitle samples
scripts/make_codecs.sh; scripts/make_p7.sh
```

The generators need the Homebrew `ffmpeg`. The real-world HDR clips come from Jellyfin's [test videos](https://repo.jellyfin.org/test-videos/) (CC BY-SA).

| Script | What it checks |
|---|---|
| `scripts/format_sweep.sh` | Plays every format sample; saves screenshots, info panel and CPU |
| `scripts/regress.sh` | 22 runtime cases: codecs, Dolby Vision, subtitles, aspect ratio, PiP, auto-advance |
| `scripts/power_bench.sh` | Whole-system power, compared with other players |
| `scripts/net_outage_test.sh`, `net_error_test.sh` | Network stalls, reconnection, HTTP errors (with `http_test_server.py`) |
| `scripts/library_test.sh`, `App/Tests/run.sh` | Library scanning and file-name parsing |

The player accepts `--do action@seconds`, `--info` and `--seconds N` for scripted runs.

## Repository layout

| Path | Contents |
|---|---|
| `App/Luce/Engine` | Demuxing, decoding, audio, subtitles, playback engine |
| `App/Luce/UI` | Player window, controls, settings, Now Playing |
| `App/Luce/Library` | Library, TMDB, Jellyfin/Emby, SQLite store |
| `scripts/` | Dependency build, test-media generators, test harnesses |
| `docs/` | Player comparison, formats, performance, development notes |

## Contributing

Issues and pull requests are welcome. Include your Mac model, macOS version, and the `I` info panel for the file. If you can, add a short sample, or the `ffprobe` output for it.

## License

Copyright (C) 2026 d0d0d9

Luce is licensed under the [GNU General Public License v3.0](LICENSE).

The bundled libraries keep their own licences (FFmpeg and FriBidi are LGPL 2.1+; the rest are BSD/MIT/ISC-style). Exact versions and sources are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This product uses the TMDB API but is not endorsed or certified by TMDB. Dolby, Dolby Vision and Dolby Atmos are trademarks of Dolby Laboratories. Luce is not affiliated with Dolby, Apple, Jellyfin, Emby or TMDB.
