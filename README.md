<div align="center">

<img src="docs/assets/icon.png" width="128" alt="Luce icon">

# Luce

**Luce Player is a free, open-source video player for macOS that gets HDR and Dolby Vision right, MKV included.**

[![Release](https://img.shields.io/github/v/release/beyond009/luce-player?include_prereleases&style=flat-square&label=release)](https://github.com/beyond009/luce-player/releases)
[![Downloads](https://img.shields.io/github/downloads/beyond009/luce-player/total?style=flat-square)](https://github.com/beyond009/luce-player/releases)
[![Platform](https://img.shields.io/badge/macOS-14%2B%20·%20Apple%20silicon-black?style=flat-square&logo=apple)](#install)
[![License](https://img.shields.io/github/license/beyond009/luce-player?style=flat-square)](LICENSE)

[**Download**](https://github.com/beyond009/luce-player/releases) · [Website](https://luce.d0d0d9.org/) · [Design](#design) · [Formats](docs/formats.md) · [Performance](docs/performance.md) · [Comparison](docs/comparison.md) · [中文说明](README.zh-CN.md)

<img src="docs/assets/screenshot.png" width="760" alt="Luce playing a 4K Dolby Vision 8.1 clip of a sunset over the sea, with the info panel open">

</div>

Luce uses FFmpeg to open the file, then hands the video to Apple's own display pipeline (`AVSampleBufferDisplayLayer`). macOS does the hardware decoding, HDR/EDR tone mapping and Dolby Vision processing, exactly as it does for QuickTime. Unlike QuickTime, Luce also opens MKV, TS/M2TS, AVI, WebM and more.

- **Dolby Vision in MKV and on UHD Blu-ray:** Profiles 5, 8.1 and 8.4, plus Profile 7 converted to 8.1 on the fly, including disc folders and `.iso` images.
- **System-quality HDR:** HDR10, HLG and HDR10+ use the display's full EDR headroom.
- **Light on power:** 6–7 % of one core for 4K60 Dolby Vision, the same whole-system power as QuickTime.
- **Small:** about 25 MB installed, a download of about 13 MB. IINA, VLC and Infuse take 150–320 MB.
- **A real library:** local and NAS folders, Jellyfin and Emby, TMDB posters, Continue Watching.
- **Tested in the real app:** a 36-format sweep, 38 damaged files, Thread Sanitizer runs and power benchmarks. See [Testing](#testing).

> [!NOTE]
> Luce is at an early stage (0.1). It is used daily on an M3 Max MacBook Pro, but releases are not yet signed or notarized. See [Install](#install).

## Why

On a Mac with an XDR display, today's free players get Dolby Vision in MKV wrong. The same Profile 5 clip, side by side:

<p align="center"><img src="docs/assets/dv-p5-compare.jpg" width="820" alt="Dolby Vision Profile 5: correct purple picture in Luce, teal picture in IINA, VLC and Elmedia"></p>

| | Luce | QuickTime | Infuse | IINA 1.5.2 | VLC 3.0.24 | Elmedia 8.3 |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| Dolby Vision Profile 5 colours | ✅ | ✅ MP4 only | ✅ | ❌ teal | ❌ teal | ❌ teal |
| Opens MKV | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ |
| Player CPU, 4K60 DV P5 | **~7 %** | ~7 % | ~13 % | ~40 % | ~26 % | ~119 % |
| App size, installed | **25 MB** | built in | 322 MB | 202 MB | 154 MB | 224 MB |
| Free and open source | ✅ | — | ❌ | ✅ | ✅ | ❌ |

Profile 5 is common in streaming rips. A player that decodes it as ordinary video shows a teal cast instead of the real picture. CPU is the player's own process (100 % = one core); readings near 100 % mean software decoding. App size is the installed `.app` bundle (Infuse 8.5.12, the other versions as above). Method and full results: [docs/comparison.md](docs/comparison.md) and [docs/performance.md](docs/performance.md).

## Design

A few decisions shape Luce. They explain what it does and what it leaves out.

**The picture comes from macOS.** Luce has no video shaders and no tone mapper of its own. Decoding, HDR/EDR tone mapping and Dolby Vision processing are done by the same system pipeline that QuickTime and the TV app use, so the picture matches Apple's reference and improves with macOS updates. Luce works upstream of that pipeline, describing each file to the system correctly:
- Profile 5 is tagged `dvh1`.
- Profile 7 is rewritten as 8.1.
- HDR10 metadata that exists only in the bitstream is carried over.
- Untagged files get sensible defaults.

Leaving the work to fixed-function hardware is also why Luce draws about as much power as QuickTime, and why it stays small. It carries no rendering engine, and its FFmpeg is built for playback only, without encoders, muxers or filters beyond the deinterlacer.

**The file is shown as it is.** There is no AI upscaling, SDR-to-HDR conversion, frame interpolation, sharpening or colour "enhancement". The few changes Luce makes restore the intended picture: deinterlacing, non-square pixels and rotation.

**A player, not a platform.** There is no account, advertising, subscription, paid tier or telemetry, and no closed-source core: all of Luce is GPL. The library is for your own files and your own Jellyfin or Emby server; Luce ships no content sources.

**The Mac's own parts.** Network-share logins and the Keychain, Now Playing and media keys, Picture in Picture and output devices all go through the system's own UI and APIs. A feature is added when it serves playback, not to lengthen a feature list.

**Measured, not claimed.** The comparisons, CPU and power figures and format coverage in this README come from scripts in this repository, and anyone can run them again.

## Install

**Requirements:** an Apple silicon Mac (M1 or later) running macOS 14 Sonoma or later. To see HDR you need an HDR display (the built-in XDR, or an external HDR monitor); on SDR screens the system tone-maps the video down.

**With Homebrew:**

```sh
brew install --cask beyond009/tap/luce
```

The cask comes from [beyond009/homebrew-tap](https://github.com/beyond009/homebrew-tap) and is updated with every release. It clears the quarantine flag after installing, so Luce opens normally; `brew upgrade --cask luce` updates it.

**By hand:**

1. Download `Luce-x.y.z.dmg` from [Releases](https://github.com/beyond009/luce-player/releases) and drag Luce to Applications.
2. The build is not notarized yet, so macOS blocks the first launch. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Alternatively, run:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Luce.app
   ```

To build it yourself instead, see [Building from source](#building-from-source).

## Performance

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/cpu-dark.svg">
  <img src="docs/assets/cpu-light.svg" width="416" alt="Player CPU during 4K 60 fps HDR playback. Dolby Vision 8.1: Luce 5.6 %, QuickTime 6.0 %, Infuse 11.6 %, IINA 40.6 %. Dolby Vision 5: Luce 6.6 %, QuickTime 7.2 %, Infuse 12.7 %, IINA 40.3 %. HDR10 AV1: Luce 5.7 %, QuickTime 6.3 %, Infuse 46.4 %, IINA 37.1 %.">
</picture>
</p>

Luce leaves decoding and HDR display to macOS, so it costs about as much as QuickTime. Whole-system power, measured from the battery while each player loops the same 4K 60 fps clip:

| File | Luce | QuickTime | Infuse 8.5 | IINA 1.5.2 |
|---|:-:|:-:|:-:|:-:|
| Dolby Vision 8.1, HEVC | **26.6 W** | 27.2 W | 26.7 W | —¹ |
| Dolby Vision 5, HEVC | **25.7 W** | 25.4 W | 27.7 W | 25.7 W |
| HDR10, AV1 (hardware) | **21.0 W** | 20.6 W | 22.0 W | —¹ |

Idle, the same Mac drew 20.7–22.1 W; differences under about 1.5 W are noise. ¹ The battery returned an invalid reading for these runs.

- **Dolby Vision Profile 7** (UHD Blu-ray), converted to 8.1 on the fly: 1–2 % CPU. Infuse uses about 44 % on the same file.
- **Software decoding** stays cheap: all 36 short format samples, hardware or software path, play at 2–6 % CPU.
- **Multichannel TrueHD** went from 105 % to about 12 % CPU after decoded PCM was merged into larger blocks.

Measured on a MacBook Pro M3 Max (macOS 26.5.2, on battery) with [`scripts/power_bench.sh`](scripts/power_bench.sh): 10 s warm-up, then about 2 minutes per run, using the battery's own power telemetry (no sudo). Details: [docs/performance.md](docs/performance.md).

## Testing

Every feature is checked in the real app on real hardware, not only in unit tests. Test media is generated by scripts, so anyone can reproduce a run, and each run keeps a screenshot and the info-panel log for every file.

| Suite | What it covers | Latest result |
|---|---|---|
| **Format sweep** · [`format_sweep.sh`](scripts/format_sweep.sh) | 36 samples: 18 video codecs and containers, 15 audio formats, 3 subtitle formats | **36 / 36 play**, 2–6 % CPU |
| **Damaged files** · [`corrupt_test.sh`](scripts/corrupt_test.sh) | 38 files with flipped bytes, zeroed blocks, truncation and broken headers, with a seek during playback | **0 crashes, 0 hangs** (34 play, 4 refuse to open cleanly) |
| **Thread Sanitizer** · [`tsan_run.sh`](scripts/tsan_run.sh) | A TSan build driven through 6 sessions of seeks, frame steps, speed changes, track switches, A-B loops and damaged input | **0 data races** |
| **Runtime regression** · [`regress.sh`](scripts/regress.sh) | 22 cases: codecs, Dolby Vision, subtitles, aspect ratio, PiP, auto-advance, audio only | Screenshot + log per case |
| **Headless engine tests** · [`App/Tests`](App/Tests) | The real engine against FFmpeg: decode-path choice, colour range, keyframe seeks, PCM merging, subtitle tags, GBK subtitles; plus 28 file-name parser cases | Pass |
| **HDR / Dolby Vision patterns** · [`gen_testsuite.py`](scripts/gen_testsuite.py), [`make_p7.sh`](scripts/make_p7.sh) | Grey patches up to 10 000 nits, colour bars, A/V sync, HDR10 / HLG / DV 5, 8.1, 8.4 and Profile 7 FEL/MEL | Checked by eye on an XDR display |
| **Network faults** · [`net_outage_test.sh`](scripts/net_outage_test.sh), [`net_error_test.sh`](scripts/net_error_test.sh) | A local HTTP server with Range, rate limits, dropped connections, auth, stalls and HTTP errors | Recovers and reconnects |
| **Media servers** · [`media_servers.sh`](scripts/media_servers.sh), [`server_test.sh`](scripts/server_test.sh) | Local Jellyfin and Emby servers: browsing, playback, progress sync | Pass |
| **Power** · [`power_bench.sh`](scripts/power_bench.sh) | Whole-system power against QuickTime, Infuse and IINA | See [Performance](#performance) |

The player takes `--info`, `--seconds N` and `--do action@seconds` for scripted runs. How to generate the media and run each suite: [docs/development.md](docs/development.md#testing).

## Features

<table>
<tr><td valign="top" width="50%">

### Picture
- **Dolby Vision** Profiles 5, 8.1 and 8.4. Profile 7 (UHD Blu-ray) is converted to 8.1 with libdovi, using 1–2 % CPU.
- **HDR10, HLG and HDR10+** with full EDR headroom.
- **Hardware decoding** for HEVC, H.264, and AV1 on M3 and later.
- **Software fallback** through FFmpeg: H.264 10-bit, VP9, AV1 on M1/M2 (dav1d), MPEG-2, VC-1/WMV, ProRes and more, with the same HDR output as the hardware path.
- **Correct geometry** for non-square pixels (DVD, HDV) and rotated phone videos.
- **Deinterlacing** of DVDs and TV recordings with bwdif, at double frame rate (25i → 50p).
- **Aspect override:** 16:9, 4:3, 1.85, 2.35, or crop to fill.

</td><td valign="top" width="50%">

### Sound
- **Multichannel PCM** up to 7.1 with the correct layout.
- **Passthrough** of AC3 and E-AC3, including Atmos.
- **Decoding** of TrueHD, DTS, FLAC and the rest.
- **Per-app output device**, remembered between launches.

### Subtitles
- **ASS / SSA** with full styling via libass.
- **SRT, WebVTT and MP4 text** with italic and bold.
- **PGS and VobSub** bitmap subtitles.
- **Adjustable styles:** size, colour, shadow/outline/box, position. Size and position also apply to PGS and VobSub, and can be changed during playback with <kbd>⌥</kbd> shortcuts.
- **Second subtitle:** a second text subtitle (embedded or external) above the main one, with its own size, colour and delay. It never overlaps the main subtitle.
- **Drawn at SDR white**, so they never glare over an HDR picture.
- **Auto-loading** of external files, with GB18030 fallback and a Simplified/Traditional Chinese preference.

</td></tr>
<tr><td valign="top">

### Playback
- **Resume** where you left off.
- **Frame-accurate seeking**, TS/M2TS included, and frame stepping.
- **A-B loop, chapters**, speed 0.5–2× with pitch preserved.
- **Audio and subtitle delay.**
- **Auto-advance** to the next file or episode.
- **Picture in Picture**, keep on top, full screen.
- **Screenshots** at full resolution with subtitles, to a file or the clipboard. HDR frames are tone-mapped to PNG or kept as HDR HEIC; Dolby Vision Profile 5 comes out in the right colours.
- **Media keys** and Control Center *Now Playing* with cover art.
- **Preview pictures** on the scrub bar for local files.
- **Trackpad and mouse wheel:** scroll vertically for volume, horizontally to seek, pinch to resize the window.
- **Volume up to 200 %** for quiet sources (AC3 / E-AC3 is decoded instead of passed through while above 100 %).
- **Info panel** (`I`): decoder path, HDR format, EDR headroom, buffer.

</td><td valign="top">

### Library <sub>(⌘L)</sub>
- **Sources:** local, external and NAS folders (Blu-ray BDMV folders and `.iso` images count as one film) (SMB servers on the local network are listed), plus Jellyfin and Emby servers, with progress synced back and the server's external subtitle files loaded.
- **TMDB metadata:** posters, overviews and episode details in the UI language, with manual rematch.
- **Stays current:** new files in local folders appear within seconds while the library is open; network shares and servers are checked every 15 minutes.
- **Browse:** Continue Watching, filters (watched, HDR / Dolby Vision, resolution) and sorting.

### Network
- **http(s), ftp, rtsp, rtmp, HLS** and `smb://` shares (mounted through macOS, Keychain login).
- **Large read-ahead buffer** (up to 60 s / 400 MB) and automatic reconnection.
- **Live streams.**

### Interface
English, Simplified Chinese and Traditional Chinese.

</td></tr>
</table>

## Keyboard shortcuts

Open a file with <kbd>⌘</kbd><kbd>O</kbd>, by dragging it onto the window or Dock icon, or with Finder's *Open With*. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> opens a network address and <kbd>⌘</kbd><kbd>L</kbd> the library.

<details>
<summary>All shortcuts</summary>

| Key | Action |
|---|---|
| <kbd>Space</kbd> | Play / pause |
| <kbd>←</kbd> <kbd>→</kbd> | Back / forward 10 s (configurable); with <kbd>⇧</kbd>, 1 minute |
| <kbd>↑</kbd> <kbd>↓</kbd> | Volume |
| <kbd>.</kbd> <kbd>,</kbd> | Step one frame forward / back |
| <kbd>L</kbd> | A-B loop: set A, set B, cancel |
| <kbd>A</kbd> <kbd>S</kbd> | Cycle audio track / subtitles |
| <kbd>⇧</kbd><kbd>S</kbd> | Cycle the second subtitle |
| <kbd>F</kbd>, double-click | Full screen |
| Click the picture | Hide / show the controls |
| Drag the control bar | Move it (double-click it to put it back) |
| <kbd>⌘</kbd><kbd>W</kbd> | Close the window (stops playback) |
| <kbd>R</kbd> | Cycle aspect ratio |
| <kbd>I</kbd> | Info panel |
| <kbd>N</kbd> <kbd>P</kbd> | Next / previous file |
| <kbd>Page Down</kbd> <kbd>Page Up</kbd> | Next / previous chapter |
| <kbd>]</kbd> <kbd>[</kbd> <kbd>\\</kbd> | Faster / slower / normal speed |
| <kbd>=</kbd> <kbd>-</kbd> | Audio delay ±0.05 s |
| <kbd>X</kbd> <kbd>Z</kbd> | Subtitle delay ±0.1 s |
| <kbd>⌥</kbd><kbd>=</kbd> <kbd>⌥</kbd><kbd>-</kbd> | Larger / smaller subtitles |
| <kbd>⌥</kbd><kbd>↑</kbd> <kbd>⌥</kbd><kbd>↓</kbd> | Move subtitles up / down |
| <kbd>⌥</kbd><kbd>0</kbd> | Reset subtitle size and position |
| <kbd>⌥</kbd><kbd>⌘</kbd><kbd>P</kbd> / <kbd>⌥</kbd><kbd>⌘</kbd><kbd>T</kbd> | Picture in Picture / keep on top |
| <kbd>⇧</kbd><kbd>⌘</kbd><kbd>S</kbd> / <kbd>⌃</kbd><kbd>⇧</kbd><kbd>⌘</kbd><kbd>S</kbd> | Screenshot to a file / to the clipboard |

</details>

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
- HDR10 metadata found only in the bitstream (SEI, AV1 metadata) is added, since the system decoder does not read it there.
- Untagged video defaults to BT.709 or BT.601; untagged PQ / HLG to BT.2020.

The engine lives in [`App/Luce/Engine`](App/Luce/Engine).

## Building from source

```sh
# 1. Tools (one time). Rust comes from https://rustup.rs
brew install xcodegen meson ninja cargo-c pkg-config
# 2. Build. The first run also builds FFmpeg and the other libraries into deps/ (about 10 min)
App/build.sh
# 3. Run
open App/build/Build/Products/Release/Luce.app
```

- `scripts/build_deps.sh` downloads FFmpeg 9.1 (LGPL build), dav1d, libass, FreeType, HarfBuzz, FriBidi and libdovi from their official sources, checks the SHA-256 of each, and builds them for macOS 14. Behind a proxy, run `PROXY=http://host:port scripts/build_deps.sh`.
- `App/build.sh` generates the Xcode project with XcodeGen and builds a Release app with the libraries embedded. Homebrew is not needed at runtime.
- To work in Xcode, run `cd App && xcodegen generate` and open `Luce.xcodeproj`.

Code layout, test media generators and the regression scripts are described in [docs/development.md](docs/development.md).

## FAQ

<details>
<summary><b>How do I get posters in the library?</b></summary>

The library fetches posters and descriptions from [TMDB](https://www.themoviedb.org/). The release builds on the [Releases](https://github.com/beyond009/luce-player/releases) page include a TMDB key, so this works out of the box. To use your own key instead, paste a free API read-access token into **Settings → Library**. If you build from source, the repository has no key: enter one in Settings, or put it in `App/Luce/Support/TMDBKey.swift` (git-ignored), using `TMDBKey.example.swift.txt` as the template. Without any key the library still works and uses frame grabs as covers.
</details>

<details>
<summary><b>Does Luce connect to the internet?</b></summary>

Only to what you point it at: the files and servers you open, Jellyfin/Emby servers you add, and TMDB (for library metadata). There is no telemetry. Luce can check GitHub for a new release (Luce menu → Check for Updates…). Automatic checks, at most once a day, happen only if you agree when Luce asks on the second launch; this can be changed in Settings → Playback. The request carries nothing but the app version.
</details>

<details>
<summary><b>Why does macOS ask to let Luce use the keychain after an update?</b></summary>

Luce keeps Jellyfin and Emby access tokens in your login keychain, not in its library database. Releases are not yet signed with a Developer ID, so macOS treats each new version as a different app and asks once whether it may read the item. Choose **Always Allow**; it will not ask again until the next update. Passwords are never stored: network addresses in the history are saved without them.
</details>

<details>
<summary><b>Why Apple silicon only?</b></summary>

Luce relies on the system's hardware decoders and EDR pipeline, and it is developed and tested on Apple silicon only. There is no Intel build.
</details>

<details>
<summary><b>How can I tell whether Dolby Vision is working?</b></summary>

Press <kbd>I</kbd>. The info panel shows the HDR format (for example `IPTPQc2 (DV)` and `Dolby Vision P5.0`), whether the system hardware path is in use, and the current EDR headroom.
</details>

<details>
<summary><b>How do I report a problem?</b></summary>

Open the file in Luce, choose **Help → Report a Problem…** and paste into the issue that opens: the diagnostics are already on the clipboard. They hold the format, decoding path, HDR state and system details, with no file names, paths or addresses. **Copy Diagnostics** is also in the Help menu and under the info panel (<kbd>I</kbd>). If Luce crashed, attach the newest `Luce-….ips` from `~/Library/Logs/DiagnosticReports`.
</details>

<details>
<summary><b>Why does HDR look brighter in IINA or Infuse?</b></summary>

Luce leaves HDR tone mapping to macOS, so the picture has the same brightness as in QuickTime and the TV app: HDR is shown as it was mastered, for a dark room. IINA and some other players render HDR themselves and lift dark and mid tones, by 2 to 4 times in our measurements, most of all in darkly graded films such as Heat. Neither is broken; they make different choices. Luce has no brightness boost, because it would mean replacing the system's tone mapping. Measurements: [docs/performance.md](docs/performance.md#hdr-brightness).
</details>

## Known limitations

- **Interlaced video** is decoded in software (to deinterlace it), which costs more CPU than the hardware path.
- **Missing features:** no online subtitle search or ProRes hardware decoding yet. Screenshots need macOS 14.4 or later.
- **Profile 7 FEL:** the full enhancement layer is dropped, as almost every player does.
- **Bitmap subtitles** (PGS/VobSub) can be resized and moved, but not recoloured.
- **Releases** are not yet signed and notarized.

More detail is in [docs/development.md](docs/development.md#known-limitations).

## Contributing

Issues and pull requests are welcome. When reporting a playback problem, include your Mac model, macOS version, and the <kbd>I</kbd> info panel for the file. If you can, attach a short sample or its `ffprobe` output.

## Acknowledgements

Luce is built on [FFmpeg](https://ffmpeg.org/), [dav1d](https://code.videolan.org/videolan/dav1d), [libass](https://github.com/libass/libass), [libdovi](https://github.com/quietvoid/dovi_tool), [FreeType](https://freetype.org/), [HarfBuzz](https://harfbuzz.github.io/) and [FriBidi](https://github.com/fribidi/fribidi). Test clips come from Jellyfin's [test videos](https://repo.jellyfin.org/test-videos/) (CC BY-SA); the Profile 5 comparison above shows one of them. The player screenshot is a Dolby Vision 8.1 clip made with [`scripts/make_demo_clip.py`](scripts/make_demo_clip.py) from Greg Zaal's CC0 HDRI [The Sky Is On Fire](https://polyhaven.com/a/the_sky_is_on_fire) (Poly Haven). Metadata is provided by [TMDB](https://www.themoviedb.org/).

## License

Copyright (C) 2026 d0d0d9

Luce is licensed under the [GNU General Public License v3.0](LICENSE).

The bundled libraries keep their own licences (FFmpeg and FriBidi are LGPL 2.1+; the rest are BSD/MIT/ISC-style). Exact versions and sources are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This product uses the TMDB API but is not endorsed or certified by TMDB. Dolby, Dolby Vision and Dolby Atmos are trademarks of Dolby Laboratories. Luce is not affiliated with Dolby, Apple, Jellyfin, Emby or TMDB.
