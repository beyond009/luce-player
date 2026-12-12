#!/bin/zsh
# Format sweep: plays each file in testsuite/formats (or the given files) with Luce (Release).
# For each file: window screenshot + info panel + CPU. The record is kept in testsuite/records/<date>-formats/.
# Usage: scripts/format_sweep.sh [files...]
cd "${0:A:h}/.."
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
OUT=testsuite/records/$(date +%Y%m%d-%H%M)-formats; mkdir -p $OUT
FILES=(${@:-testsuite/formats/*.*(.)})
TSV=$OUT/results.tsv
print -r -- $'file\tcpu%\tvideo\tdecode\trender\taudio\tsubtitles\tenqueued\tlog_errors' > $TSV
for f in $FILES; do
  n=${f:t}; b=${n//./_}   # With extensions, so o_music.flac and o_music.mp3 do not overwrite each other
  pkill -x Luce; sleep 0.4
  $APP $f --info --seconds 3.6 > $OUT/$b.log 2>&1 &
  p=$!
  sleep 2.4
  cpu=$(top -l 2 -s 1 -pid $p -stats cpu | tail -1 | tr -d ' ')
  wid=$(scripts/winpick Luce "$n" 2>/dev/null)
  [[ -n $wid ]] && screencapture -x -o -l$wid $OUT/$b.png || screencapture -x $OUT/$b.png
  wait $p 2>/dev/null
  g() { grep -m1 -E "^ $1" $OUT/$b.log | sed -E "s/^ $1 +//" | tr -s ' ' ; }
  vid=$(g Video); dec=$(grep -m1 -E '^ Decode' $OUT/$b.log | sed -E 's/^ Decode +//; s/ +Render.*//' | tr -s ' ')
  ren=$(grep -m1 -E '^ Decode' $OUT/$b.log | sed -E 's/.*Render +//' | tr -s ' ')
  aud=$(g Audio); sub=$(g Subtitles); enq=$(g Enqueued)
  err=$(grep -v '^\[' $OUT/$b.log | grep -v '^ ' | grep -iE 'error|fail|失败|错误' | head -2 | tr '\n' ' ')
  print -r -- "$n"$'\t'"$cpu"$'\t'"$vid"$'\t'"$dec"$'\t'"$ren"$'\t'"$aud"$'\t'"$sub"$'\t'"$enq"$'\t'"$err" >> $TSV
  echo "$n cpu=$cpu | $dec | $aud"
done
echo "OUT=$OUT"
