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
