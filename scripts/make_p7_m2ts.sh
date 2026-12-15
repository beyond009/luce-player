#!/bin/bash
# Dolby Vision Profile 7 laid out as on UHD Blu-ray discs: the base layer and the enhancement layer (with the RPU)
# in two separate PIDs of one M2TS, from the single-track files that scripts/make_p7.sh makes.
#   PID 0x1011  base layer, HEVC 4K HDR10
#   PID 0x1015  enhancement layer, HEVC 1080p, carrying the RPU (NAL 62); no DOVI descriptor, as on real discs
#   PID 0x1100, 0x1101  AC-3 sine tracks (440 Hz, 880 Hz)
# Output: testsuite/p7/P7-FEL-dual.m2ts, P7-MEL-dual.m2ts.
# Then scripts/make_bluray_fixture.py --dv builds a disc folder from them (two clips, played through the concat demuxer).
set -euo pipefail
cd "$(dirname "$0")/../testsuite/p7"
FF=/opt/homebrew/bin/ffmpeg
MKV=$(ls -d /Applications/MKVToolNix*.app | tail -1)/Contents/MacOS/mkvmerge
W=work-dual; mkdir -p $W
for T in FEL MEL; do
  [ -f P7-$T.mkv ] || { echo "P7-$T.mkv is missing: run scripts/make_p7.sh first" >&2; exit 1; }
  FPS=$(/opt/homebrew/bin/ffprobe -v error -select_streams v -show_entries stream=r_frame_rate -of csv=p=0 P7-$T.mkv)
  SECS=$(/opt/homebrew/bin/ffprobe -v error -show_entries format=duration -of csv=p=0 P7-$T.mkv)
  echo "$T: split into base and enhancement layers ($FPS fps, ${SECS%.*} s)"
  $FF -v error -y -i P7-$T.mkv -map 0:v -c copy -bsf:v hevc_mp4toannexb -f hevc $W/p7.hevc
  dovi_tool demux $W/p7.hevc --bl-out $W/bl.hevc --el-out $W/el.hevc >/dev/null
  # mkvmerge gives raw HEVC correct timestamps (B-frames); ffmpeg then writes the two layers to their disc PIDs
  $MKV -q -o $W/layers.mkv --default-duration "0:${FPS}p" $W/bl.hevc --default-duration "0:${FPS}p" $W/el.hevc
  $FF -v error -y -i $W/layers.mkv \
      -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$SECS" \
      -f lavfi -i "sine=frequency=880:sample_rate=48000:duration=$SECS" \
      -map 0:v:0 -map 0:v:1 -map 1:a -map 2:a -c:v copy -c:a ac3 -b:a 192k -map_metadata -1 \
      -f mpegts -mpegts_m2ts_mode 1 -streamid 0:0x1011 -streamid 1:0x1015 -streamid 2:0x1100 -streamid 3:0x1101 \
      P7-$T-dual.m2ts
done
rm -rf $W
ls -la *-dual.m2ts
