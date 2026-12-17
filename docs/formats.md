# Supported formats

Tested on an M3 Max running macOS 26.5.2.

- **Short samples:** `scripts/make_formats.sh` generates them; `scripts/format_sweep.sh` plays each file, then saves a screenshot, the info panel and the CPU reading.
- **Real-world files:** Jellyfin's test clips plus generated Profile 7 files (`scripts/make_p7.sh`) were checked by hand.

**Hardware** means macOS VideoToolbox decodes the video. **Software** means the bundled FFmpeg decodes it. Either way, the frames go to the same system display layer, so HDR handling and colour management are the same.

## Video

| Codec | Path | Notes |
|---|---|---|
| HEVC / H.265 (8/10-bit, 4:2:0, 4:2:2, 4:4:4) | Hardware | HDR10, HLG, HDR10+ |
| Dolby Vision Profile 5, 8.1, 8.4 | Hardware | Profile 5 is tagged `dvh1`; without it the system shows it teal. If Profile 5 has to be decoded in software, each frame is converted to HDR10 on the GPU |
| Dolby Vision Profile 7 (UHD Blu-ray) | Hardware | Enhancement layer dropped; RPU converted to 8.1 with libdovi. Works both for single-track files (MKV) and for discs, where the enhancement layer is a separate stream |
| H.264 / AVC (8-bit, 4:2:0) | Hardware | Includes Constrained Baseline (phones, web) |
| H.264 High 10 / 4:2:2 / 4:4:4 | Software | The system decoder rejects these profiles |
| AV1 | Hardware on M3 and later; software (dav1d) on M1/M2 | |
| VP9, VP8 | Software | |
| MPEG-2, MPEG-1, MPEG-4 Part 2 / DivX / Xvid | Software | |
| VC-1 / WMV | Software | |
| ProRes 422 (Proxy, LT, Standard, HQ), 4444, 4444 XQ | System | On the ProRes engine of M1 Pro/Max and later; other chips use Apple's software decoder. MOV and MKV. ProRes RAW is not supported |
| DNxHD/HR, MJPEG | Software | Full-range JPEG colours are kept |

Untagged video is treated as BT.709 if HD and BT.601 if SD; PQ or HLG video with the primaries or matrix left out is treated as BT.2020. Non-square pixels and rotation metadata are applied.

HDR10 static metadata (mastering display, MaxCLL / MaxFALL) is taken from the container, or from the first frame's HEVC / H.264 SEI or AV1 metadata OBU when the container has none, as in many MKV files. The system decoder does not read it from the bitstream itself, so without this step it would tone-map without knowing the mastering peak. A mastering record with a zero peak is ignored. The info panel (`I`) shows where it came from.

Interlaced video (1080i TV recordings, DVDs) goes to the software path and through FFmpeg's bwdif deinterlacer, one output frame per field (25i → 50p). Progressive frames in mixed streams pass through untouched. Deinterlacing can be turned off in Settings → Playback, which puts interlaced H.264 back on the hardware path.

## Containers

MKV / WebM, MP4 / MOV / M4V, TS / M2TS (Blu-ray), AVI, FLV, WMV / ASF, MPG / VOB, and anything else the bundled FFmpeg can demux.

**Blu-ray folders** (unencrypted BDMV backups) open as one film, in the player and in the library. The main title is the playlist (`BDMV/PLAYLIST/*.mpls`) with the longest running time, each clip counted once, so decoy playlists that repeat a clip lose; playlists whose clips are missing are skipped. A title made of several clips is played through FFmpeg's concat demuxer. Audio and subtitle languages come from the playlist, since M2TS carries none. Dolby Vision on UHD discs plays as Dolby Vision: the enhancement layer is a separate stream there, and each frame gets its RPU from it. Menus, angles, playlist chapters and other titles on the disc are not offered.

**Blu-ray images** (`.iso`, unencrypted) are mounted read-only with `hdiutil`, the disk-image tool that comes with macOS, and then played like a Blu-ray folder. The mount is hidden from Finder and goes away a few seconds after playback ends, or when Luce quits. In the library, an image that turns out to hold no Blu-ray, such as an installer, a data disc or a DVD, is left out. DVD images are not supported.

TS and M2TS have no keyframe index. Luce looks for the nearest keyframe before the target itself, so seeking and frame stepping are exact in these files too.

## Audio

| Codec | How it plays |
|---|---|
| AC3, E-AC3 (incl. Atmos) | Passed through to the system at 1×; decoded to PCM at other speeds |
| TrueHD, DTS / DTS-HD, FLAC, ALAC, AAC, Opus, Vorbis, MP3, MP2, WMA, PCM | Decoded to PCM, up to 7.1 with the correct channel layout |

Audio-only files (MP3, FLAC, M4A, WAV…) show their embedded cover art.

## Subtitles

| Format | Rendering |
|---|---|
| ASS / SSA (embedded or external) | libass, full styling and fonts |
| SRT, WebVTT, MP4 text (mov_text) | Luce's own text layer: italic and bold are kept; size, colour, outline, box and position are configurable |
| PGS (Blu-ray), VobSub (DVD), DVB | Bitmaps as authored; size and position follow the subtitle settings |

- External subtitle files next to the video load automatically, e.g. `movie.srt` or `movie.chs.ass`.
- Text files that aren't UTF-8 are read as GB18030.
- Subtitles are drawn at SDR white, so they don't glare over an HDR picture.

## Network

http(s), ftp, rtsp, rtmp, HLS, and `smb://` (mounted through macOS). Jellyfin and Emby servers can also be used as library sources.

## Not supported yet

- **Dolby Vision Profile 7 full enhancement layer (FEL):** the enhancement layer is dropped, as most players do.
- **Bitmap subtitle restyling:** PGS / VobSub subtitles can be resized and moved, but not recoloured.
