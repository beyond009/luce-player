# Performance and power

## Whole-system power, 4K 60 fps HDR

- **Date:** 2026-12-11.
- **Machine:** MacBook Pro 14" M3 Max, built-in XDR display, macOS 26.5.2, on battery.
- **Files:** Jellyfin test clips (CC BY-SA), looped into 4-minute MP4s so that QuickTime can open them too.
- **Tool:** `scripts/power_bench.sh`. For each (player, file) pair it plays the file, warms up for 10 s, and then measures about 2 minutes. Power is the battery's own average system load (`AppleSmartBattery` telemetry, no sudo needed).

| File | Luce | QuickTime | Infuse 8.5 | IINA 1.5.2 |
|---|---|---|---|---|
| Dolby Vision 8.1, HEVC | **26.6 W** · 5.6 % | 27.2 W · 6.0 % | 26.7 W · 11.6 % | invalid¹ · 40.6 % |
| Dolby Vision 5, HEVC | **25.7 W** · 6.6 % | 25.4 W · 7.2 % | 27.7 W · 12.7 % | 25.7 W · 40.3 % |
| HDR10 AV1 (hardware) | **21.0 W** · 5.7 % | 20.6 W · 6.3 % | 22.0 W · 46.4 % | invalid¹ · 37.1 % |

Each cell gives whole-system power, then the player process's own CPU (100 % = one core).

- With nothing playing, the system drew 22.1 W at the start and 20.7 W at the end.
- About 14 % of CPU was busy with other background work during the whole run.
- Differences under about 1.5 W are within noise.
- ¹ The battery reported a negative reading for these runs, so they are discarded.

**What this shows:** Luce draws about the same power as QuickTime. Both hand decoding and HDR display to the system. Luce's own process uses half or less of Infuse's CPU and about a seventh of IINA's.

## Dolby Vision Profile 7 (UHD Blu-ray)

Luce converts the P7 enhancement-layer metadata to Profile 8.1 on the fly with libdovi. Player CPU is 1–2 %. Infuse uses about 44 % on the same file.

## Small samples

All 36 short format samples (720p and below) play at 2–6 % player CPU, whether decoded in hardware or software. See [formats.md](formats.md).

Multichannel TrueHD needed one fix: it decodes into 40-sample frames, about 1200 per second. Luce now merges the decoded PCM into blocks of at least 1024 frames. That brought CPU from 105 % to about 12 %.

## Memory

Memory footprint during playback, from `scripts/soak.sh` and single runs, on an M-series Mac (December 2026):

| Content | Decoding | Footprint |
|---|---|---|
| 4K Dolby Vision 8.1, 33 Mbit/s | hardware | 320–410 MB |
| 720p / 1080p HEVC, H.264, AV1 | hardware | 60–85 MB |
| 720p MPEG-4 Part 2 | software | about 230 MB |
| 1080i H.264, deinterlaced | software | about 770 MB |
| 4K 60 fps 10-bit VP9 | software | about 1.4 GB |

Software-decoded pictures are held uncompressed, both in the read-ahead buffer (at most 256 MB) and in the queue the system display layer accepts. That is why the software cases use more. The figures level off within seconds and stay there.

Over 14 minutes of 4K Dolby Vision playback with seeks, the footprint did not grow (lowest value 356 MB in the first third, 324 MB in the last). Open files and threads stayed the same. Playing 50 short files in a row in one window gave the same result: lowest footprint 112 → 88 MB, open files 94 → 94.

## HDR brightness

Luce does not choose how bright HDR looks: macOS does, exactly as for QuickTime. Players that render HDR themselves apply their own tone curve and can look much brighter.

- **Date:** 2026-12-13. Same Mac and built-in display as above.
- **Tool:** [`scripts/hdrcap.swift`](../scripts/hdrcap.swift) captures a player window with ScreenCaptureKit's HDR preset and reads linear values, where 1.0 is SDR white. An ordinary screenshot cannot be used, because it is always tone-mapped to SDR.

**Grey ramp (PQ, 0 to 10 000 nits).** PQ 203 nits is shown at 1.0, the BT.2408 reference white, and the brightest steps reach 2.71, the screen's EDR headroom at that brightness setting. With **Settings → Playback → HDR** turned off (macOS 26), the same ramp stops at 1.0. Dolby Vision Profile 5 gives the same values on the hardware path and on the software path (GPU conversion).

**Luce and QuickTime.** The same HDR10 frame gives the same picture in both players: screenshots match to within one code value (median luma 67 and 67, 95th percentile 85 and 85, out of 255).

**Luce and IINA.** Mean of the centre of one frame, linear:

| Film (HDR10, mastered at 1000 nits) | Luce | IINA 1.5.2 | IINA / Luce |
|---|:-:|:-:|:-:|
| Heat (1995) | 0.022 | 0.084 | 3.8× |
| Blade Runner (1982) | 0.184 | 0.598 | 3.3× |
| The Matrix Revolutions (2003) | 0.022 | 0.047 | 2.1× |

IINA lifts dark scenes the most, so the darkest film differs the most. The metadata of the three films is almost the same; the difference comes from the grading. Sampled over 24 frames, the average Heat frame is about 0.9 nits, against 2.2 nits for The Matrix Revolutions and 4.5 nits for Blade Runner.

**What this shows:** Luce shows HDR at the brightness it was mastered for, viewed in a dark room, as QuickTime and the TV app do. In a lit room some films look dark. Luce does not brighten them, because that would mean replacing the system's tone mapping with its own.
