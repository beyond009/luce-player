#!/bin/bash
# Synthesise Dolby Vision Profile 7 dual-layer test files (FEL and MEL), plus reference files converted to 8.1 by dovi_tool.
#   Base layer:        Jellyfin 4K HDR10 sample (HDR10-compatible, as on a P7 disc)
#   Enhancement layer: 1080p neutral grey HEVC (a P7 enhancement layer is a quarter of the base layer's area)
#   RPU:               real P7 RPU from the dovi_tool test assets (fel_orig.bin / mel_orig.bin), copied to every frame
# Output: testsuite/p7/P7-FEL.mkv, P7-MEL.mkv, and the references P7-FEL_ref81.mkv, P7-MEL_ref81.mkv
set -euo pipefail
cd "$(dirname "$0")/../testsuite/p7"
FF=/opt/homebrew/bin/ffmpeg
MKV=$(ls -d /Applications/MKVToolNix*.app | tail -1)/Contents/MacOS/mkvmerge
SRC="../real/src/Test Jellyfin 4K HEVC HDR10 40M.mp4"
SECS=${SECS:-20}

W=work; mkdir -p $W
echo "1. Base layer (${SECS} s)"
$FF -v error -y -t $SECS -i "$SRC" -map 0:v -c copy -bsf:v hevc_mp4toannexb $W/bl.hevc
N=$(/opt/homebrew/bin/ffprobe -v error -count_packets -select_streams v -show_entries stream=nb_read_packets -of csv=p=0 $W/bl.hevc)
FPS=$(/opt/homebrew/bin/ffprobe -v error -select_streams v -show_entries stream=r_frame_rate -of csv=p=0 "$SRC")
echo "   frames: $N  frame rate: $FPS"

echo "2. Enhancement layer: 1080p neutral grey"
$FF -v error -y -f lavfi -i "color=c=0x808080:s=1920x1080:r=$FPS" -frames:v $N -pix_fmt yuv420p10le \
    -c:v libx265 -preset ultrafast -x265-params "log-level=error:keyint=$(( ${FPS%/*} / ${FPS#*/} ))" $W/el.hevc

for T in FEL MEL; do
  t=$(echo $T | tr A-Z a-z)
  echo "3. $T: copy the RPU to every frame, inject it into the enhancement layer, interleave with the base layer"
  echo "{\"duplicate\":[{\"source\":0,\"offset\":0,\"length\":$((N - 1))}]}" > $W/dup.json
  dovi_tool editor -i src/${t}_orig.bin -j $W/dup.json -o $W/rpu_$t.bin >/dev/null
  dovi_tool inject-rpu -i $W/el.hevc --rpu-in $W/rpu_$t.bin -o $W/el_$t.hevc >/dev/null
  dovi_tool mux --bl $W/bl.hevc --el $W/el_$t.hevc -o $W/p7_$t.hevc >/dev/null
  $MKV -q -o P7-$T.mkv --default-duration "0:${FPS}p" $W/p7_$t.hevc
  echo "4. $T reference: dovi_tool's official conversion to 8.1"
  dovi_tool -m 2 convert --discard $W/p7_$t.hevc -o $W/ref81_$t.hevc >/dev/null
  $MKV -q -o P7-${T}_ref81.mkv --default-duration "0:${FPS}p" $W/ref81_$t.hevc
done
rm -rf $W
ls -la *.mkv
