#!/bin/bash
# Codec / container compatibility test files -> testsuite/codecs/
# Covers: system hardware path (H.264, TS/M2TS Annex-B) and software fallback (H.264 10-bit, VP9, MPEG-2, WMV)
# The HDR sources are the synthetic grey ramp (F1-HDR10_gray), so you can check the software path matches the hardware path.
set -euo pipefail
cd "$(dirname "$0")/../testsuite"
FF="/opt/homebrew/bin/ffmpeg -v error -y"
mkdir -p codecs; cd codecs
HDRSRC=../F1-HDR10_gray.mkv
SDRSRC=../F0-SDR_color.mkv
REAL="../real/src/Test Jellyfin 4K HEVC HDR10 40M.mp4"
HDR_TAGS="-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc"

echo "1. H.264 8-bit SDR (MP4 / MKV)            -> hardware"
$FF -i $SDRSRC -t 8 -vf scale=1920:-2 -c:v libx264 -preset fast -crf 20 -pix_fmt yuv420p h264_sdr.mp4
$FF -i h264_sdr.mp4 -c copy h264_sdr.mkv
echo "2. H.264 SDR in TS (Annex-B)              -> hardware"
$FF -i h264_sdr.mp4 -c copy -bsf:v h264_mp4toannexb h264_sdr.ts
echo "3. HEVC HDR10 in M2TS (Annex-B, real 4K)  -> hardware"
$FF -t 15 -i "$REAL" -map 0:v -c copy -bsf:v hevc_mp4toannexb -f mpegts -mpegts_m2ts_mode 1 hevc_hdr10.m2ts
echo "4. HEVC HDR10 grey ramp (MKV)             -> hardware, baseline for comparison"
$FF -i $HDRSRC -t 8 -c copy hevc_hdr10_gray.mkv
echo "5. H.264 10-bit HDR10 grey ramp           -> software"
$FF -i $HDRSRC -t 8 -c:v libx264 -preset fast -crf 16 -pix_fmt yuv420p10le $HDR_TAGS h264_10bit_hdr10_gray.mkv
echo "6. VP9 10-bit HDR10 grey ramp (WebM)      -> software"
$FF -i $HDRSRC -t 8 -vf scale=1920:-2 -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 8M -pix_fmt yuv420p10le -profile:v 2 $HDR_TAGS vp9_hdr10_gray.webm
echo "7. MPEG-2 SDR (TS)                        -> software"
$FF -i $SDRSRC -t 8 -vf scale=1920:-2 -c:v mpeg2video -b:v 15M -pix_fmt yuv420p mpeg2_sdr.ts
echo "8. WMV2 SDR (AVI)                         -> software"
$FF -i $SDRSRC -t 8 -vf scale=1280:-2 -c:v wmv2 -b:v 8M wmv2_sdr.avi
ls -la
