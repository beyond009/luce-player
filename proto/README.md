# PlayerProto: proof-of-concept HDR / Dolby Vision player

- Video: FFmpeg demux (no decoding) → CMSampleBuffer → AVSampleBufferDisplayLayer, so the system decodes in hardware and handles HDR, EDR and Dolby Vision itself.
- Audio:
  - AC3 / EAC3 (including EAC3-JOC Atmos) passes straight through to the system, which decodes and spatialises it.
  - Every other format is decoded by FFmpeg to multichannel float PCM with a channel layout (up to 7.1), and the system downmixes or spatialises it for the output device.
- Subtitles:
  - Text subtitles (SRT/ASS...) are shown with styling stripped, bottom centre, white text on a black shadow.
  - Bitmap subtitles (PGS/VobSub) are placed at their original position.
  - Subtitles sit on an ordinary SDR layer, so they never glare on an HDR picture.
  - When a seek lands after a subtitle started, a second file handle reads the subtitle track back 10 s to recover anything still on screen.
- Sync: both renderers hang off one AVSampleBufferRenderSynchronizer, which uses the audio clock as master.
- Seeking: jump to the nearest keyframe before the target; frames from there up to the target are decoded but not displayed (DoNotDisplay), and audio before the target is dropped, so the seek is frame-accurate.

    ./build.sh          # needs: brew install ffmpeg pkg-config
    ./PlayerProto <file> [--seconds N] [--tag hvc1|dvh1] [--seek-test when:target]
                         [--no-passthrough] [--audio N] [--sub N]   # N counts from 1; 0 turns the track off

Keys: Space play/pause, ← → back/forward 10 s, A cycle audio track, S cycle subtitles (through to off). Drag the progress bar to seek.

Limitations:
- Atmos objects in TrueHD and DTS:X objects are lost; only the channel bed is kept, up to 7.1.
- No ASS styling or effects (positioning, fonts, karaoke); that needs libass.
- Bitmap subtitles (PGS) are implemented but untested, for lack of a sample.
- Rejects TS / Annex-B streams with no extradata.

Track tests (2026-12-11, testsuite/mixed/lake_mixed.mkv): EAC3 5.1 passthrough, TrueHD 5.1, FLAC 7.1, DTS 5.1 and AAC 2.0 all play with the renderer status ok.
SRT, ASS and subtitles after a seek all display correctly; screenshots are in testsuite/shots_v2/_sheet_subs.jpg and proto_subseek.jpg.

Seek checks (2026-12-11):
- Synthetic avsync clip, seek from 2 s to 6 s: the timecode burned into the frame read 7.382 against a player clock of 7.38.
- DV P5 still shows the correct colour after a seek.
- 5.1 EAC3 decodes and downmixes correctly.

## Results (2026-12-11, M3 Max, 4K 60 fps real samples)
| Sample | Colour | CPU | Screen EDR headroom |
|---|---|---|---|
| DV P5 (MKV, sent as dvh1) | ✅ purple, correct | 3.0% | 2.67x |
| DV P5 forced to hvc1 (control) | ❌ teal | n/a | 1.00x (treated as SDR) |
| DV P8.1 / P8.4 | ✅ | 1.5% / 2.3% | 2.67x |
| HDR10 / HDR10+ | ✅ | 2.7% / 1.8% | 2.67x |
| AV1 HDR10 | ✅ | 1.2% | 2.67x |

The CPU figures cover only this process; system decoding services are not counted.
Screenshots: testsuite/shots_v2/proto_*.jpg and _sheet_proto.jpg

## Dolby Vision Profile 7 (UHD Blu-ray dual layer)
Converted to 8.1 live during playback:
1. Every enhancement-layer NAL (wrapped in NAL 63) is dropped.
2. Each frame's RPU (NAL 62) goes through libdovi `dovi_convert_rpu_with_mode(rpu, 2)`, the same conversion as `dovi_tool -m 2 convert --discard`.
3. The system receives 8.1 (dvvC, compatibility id 1).

This mirrors what Infuse and other players do: the FEL residual is not applied; only the base layer plus the dynamic metadata is used.

Test files: `scripts/make_p7.sh` builds `testsuite/p7/`:
- Base layer: the Jellyfin HDR10 sample.
- Enhancement layer: neutral grey.
- RPU: the real P7 FEL/MEL RPU from the dovi_tool test assets.
- References: dovi_tool's official conversion of each file to 8.1.

Results (2026-12-11):
- FEL and MEL: every RPU converted with zero failures, colour matches the references, CPU 1–2%.
- Comparison on the same file:
  - Infuse: correct colour, CPU 44%.
  - IINA: matches its HDR10 rendering (it ignores DV).
  - Elmedia and VLC: dim (SDR conversion).
- Screenshots: `testsuite/shots_v2/_sheet_p7.jpg` and `_sheet_p7_players.jpg`.
