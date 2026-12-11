#!/bin/zsh
# Play every file in testsuite/formats for a few seconds and summarise what the player reports
# (decoder, audio, subtitles, frames sent, errors). Geometry files (v_dvd*, v_anamorphic*, v_rotate*, v_interlaced*)
# also get a window screenshot. Usage: scripts/format_test.sh [pattern]   output: /tmp/fmttest/{summary.tsv,*.log,*.png}
set -u
cd "${0:A:h}/.."
OUT=/tmp/fmttest; rm -rf $OUT; mkdir -p $OUT
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
printf "file\tvideo\tdecoder\taudio\tsubs\tsent\tproblems\n" > $OUT/summary.tsv
for f in testsuite/formats/${1:-*}; do
  n=${f:t}
  extra=(); [[ $n == s_* ]] && extra=(--sub 1)
  $APP "$PWD/$f" --seconds 5 --info $extra > $OUT/$n.log 2>&1 &
  P=$!
  if [[ $n == v_dvd* || $n == v_anamorphic* || $n == v_rotate* || $n == v_interlaced* || $n == s_* || $n == o_* ]]; then
    sleep 3.2; caffeinate -u -t 1
    id=$(scripts/winid_title Luce); [[ -n $id ]] && screencapture -x -o -l $id $OUT/${n%.*}.png
  fi
  wait $P
  info=$(sed -n '/^\[info\]/,/^\[\/info\]/p' $OUT/$n.log)
  get() { echo "$info" | grep -m1 "^ *$1" | sed -E "s/^ *$1 +//" }
  problems=$(grep -v -E '^\[|^ |^$|^do |\[info\]' $OUT/$n.log | grep -i -E 'error|fail|失败|invalid|unsupported|不支持|打不开' | sort -u | head -3 | tr '\n' ' ')
  [[ -z $info ]] && problems="没有打开 $problems"
  printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$n" "$(get 视频)" "$(get 解码)" "$(get 音频)" "$(get 字幕)" "$(get 已送入)" "$problems" >> $OUT/summary.tsv
done
column -t -s $'\t' $OUT/summary.tsv
