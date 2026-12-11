# How other macOS players handle HDR and Dolby Vision

This comparison shows why Luce exists.

- **Date:** 2026-12-11.
- **Machine:** MacBook Pro M3 Max, built-in XDR display, macOS 26.5.2.
- **Players:** QuickTime 10.5, IINA 1.5.2, Infuse 8.5.12, Elmedia Player 8.3 (App Store), VLC 3.0.24.
- **Files:** Jellyfin's 4K 60 fps test clips (CC BY-SA), muxed into MKV (and MP4 for QuickTime).
- **Method:** each player opened each file. We captured the window with `screencapture -l` and sampled the player process's CPU with `top`.

## Results

| | QuickTime | IINA 1.5.2 | Infuse | Elmedia | VLC 3.0.24 |
|---|---|---|---|---|---|
| Plays every file | ✅ (MP4 only) | ✅ | ✅ | ✅ | ✅ |
| **Dolby Vision Profile 5 colours** | ✅ | ❌ teal | ✅ | ❌ teal | ❌ teal |
| Rendering path (inferred) | system layer | own HDR output | own HDR output | likely SDR | likely SDR |
| CPU: DV P5 | 13 % | 37 % | 12 % | **119 %** | 26 % |
| CPU: DV 8.1 | 15 % | 27 % | 13 % | **82 %** | 28 % |
| CPU: DV 8.4 | 14 % | 51 % | 12 % | **117 %** | 28 % |
| CPU: HDR10 (HEVC) | 10 % | 22 % | 40 % | 48 % | 27 % |
| CPU: HDR10+ | 12 % | **113 %** | 47 % | **117 %** | 29 % |
| CPU: AV1 HDR10 | 13 % | 26 % | 46 % | **175 %** | **187 %** |

CPU covers only the player's own process. It was sampled once, about 5 s into playback, so treat it as a rough guide. Readings near or above 100 % mean software decoding.

Luce's figures, measured with the same method and in a longer whole-system power test, are in [performance.md](performance.md).

## Telling whether Profile 5 is right

Profile 5 has no backward-compatible base layer. Its pixels are in Dolby's IPTPQc2 colour space and only look right after Dolby Vision processing. Decoded as ordinary video, the picture turns teal. In Jellyfin's sample the correct picture is purple, matching the 8.1 and HDR10 versions of the same clip. QuickTime reproduces the teal picture if the same stream is tagged `hvc1` instead of `dvh1`.

## Inferring the rendering path

A synthetic grey ramp from 100 to 4000 nits (`F1-HDR10_gray`) looks different in each player's screenshot:
- **QuickTime:** the patches get brighter step by step. The system tone-maps the whole range, which is typical of the system display layer.
- **IINA and Infuse:** every patch above 100 nits clips to the same white. The players output values above SDR white, so they do output HDR.
- **Elmedia and VLC:** everything sits below SDR white. They probably convert to SDR first and leave the XDR headroom unused. VLC 3.x is known to do this.

Screenshots are SDR, so they show only whether a file plays, whether colours are badly wrong, and which rendering path a player probably uses. Judging highlight brightness needs a person looking at an HDR display.
