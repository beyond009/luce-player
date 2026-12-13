#!/bin/zsh
# Regression run: for each entry, launch Luce (Release), capture the player window at the given second, record CPU, then quit.
# Usage: scripts/regress.sh [entry-name prefix...]   Output: testsuite/regress/<name>.png and log
cd "${0:A:h}/.."
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
OUT=testsuite/regress; mkdir -p $OUT
T=testsuite
# name | capture second | window-title fragment | arguments...
CASES=(
"h264_mp4|4|h264_sdr|$T/codecs/h264_sdr.mp4"
"hevc_m2ts|4|hevc_hdr10|$T/codecs/hevc_hdr10.m2ts"
"av1_sw|5|v_av1|$T/formats/v_av1.mkv"
"wmv2|3|v_wmv2|$T/formats/v_wmv2.wmv"
"dv5|5|DV5|$T/real/R-F4-DV5_jellyfin.mkv"
"dv81|5|DV81|$T/real/R-F5-DV81_jellyfin.mkv"
"anamorphic|3|anamorphic|$T/formats/v_anamorphic_h264.mkv"
"rotate90|3|rotate90|$T/formats/v_rotate90.mp4"
"srt_gbk_chapter|6|ep01|$T/features/ep01.mkv --do nextChapter@3"
"speed_delay|6|ep01|$T/features/ep01.mkv --do speedUp@2 --do audioDelayUp@3 --do subDelayUp@4 --info"
"ass_ext|6|ext_test|$T/ass/ext_test.mkv"
"ass_embedded|8|ass_embedded|$T/ass/ass_embedded.mkv"
"pgs|5|supsample|$T/pgs/supsample.mkv"
"mixed_truehd|6|lake_mixed|$T/mixed/lake_mixed.mkv --audio 2 --sub 1"
"audio_flac|4|o_music|$T/formats/o_music.flac"
"audio_cover|3|o_music_cover|$T/formats/o_music_cover.mp3"
"aspect_235|5|ep01|$T/features/ep01.mkv --do cycleAspect@2 --do cycleAspect@2.3 --do cycleAspect@2.6 --do cycleAspect@2.9"
"fill_window|6|ep01|$T/features/ep01.mkv --do cycleAspect@1.5 --do cycleAspect@1.7 --do cycleAspect@1.9 --do cycleAspect@2.1 --do cycleAspect@2.3"
"fill_fullscreen_sub|9|ep01|$T/features/ep01.mkv --do toggleFullScreen@1 --do cycleAspect@4 --do cycleAspect@4.2 --do cycleAspect@4.4 --do cycleAspect@4.6 --do cycleAspect@4.8"
"fill_fullscreen_ass|10|ext_test|$T/ass/ext_test.mkv --do toggleFullScreen@1 --do cycleAspect@4 --do cycleAspect@4.2 --do cycleAspect@4.4 --do cycleAspect@4.6 --do cycleAspect@4.8"
"autonext|36|ep02|$T/features/ep01.mkv --seek-test 2:27"
"pip|6|ep01|$T/features/ep01.mkv --do togglePiP@2"
)
for c in $CASES; do
  IFS='|' read name at title args <<< "$c"
  if (( $# )); then ok=0; for p in "$@"; do [[ $name == $p* ]] && ok=1; done; (( ok )) || continue; fi
  ${=APP} ${(z)args} > $OUT/$name.log 2>&1 &
  pid=$!
  sleep $((at - 2))
  cpu=$(top -l 3 -s 1 -pid $pid -stats cpu | tail -1 | tr -d ' ')
  wid=$(scripts/winpick Luce "$title" 2>/dev/null)
  if [[ $name == fill_fullscreen* || $name == pip ]]; then screencapture -x $OUT/$name.png
  elif [[ -n $wid ]]; then screencapture -x -o -l$wid $OUT/$name.png
  fi   # no window found: no picture (a whole-screen capture would show whatever else is open)
  echo "$name cpu=${cpu}% wid=${wid:-none}"
  kill $pid 2>/dev/null; sleep 1; kill -9 $pid 2>/dev/null
done
