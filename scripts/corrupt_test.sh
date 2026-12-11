#!/bin/zsh
# Robustness test: play every damaged file in testsuite/corrupt (made by scripts/make_corrupt.py), with a seek during playback.
# For each file: exit status, whether macOS wrote a crash report, and if Luce is still running after the time limit, its CPU and a window screenshot.
# Verdict:  ok      quit normally after --seconds
#           crash   killed by a signal or a new crash report appeared
#           alive   still running at the limit (normal if it shows an error message; check the screenshot) -> killed
#           spin    still running at the limit and using > 50% CPU (stuck in a loop)
# Usage: scripts/corrupt_test.sh [files...]   Records: testsuite/records/<date>-corrupt/
cd "${0:A:h}/.."
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
[[ -n $LUCE_APP ]] && APP=$LUCE_APP
OUT=testsuite/records/$(date +%Y%m%d-%H%M)-corrupt; mkdir -p $OUT
FILES=(${@:-testsuite/corrupt/*(.)})
TSV=$OUT/results.tsv
print -r -- $'file\tverdict\texit\tcpu%\tnote' > $TSV
DIAG=~/Library/Logs/DiagnosticReports
for f in $FILES; do
  n=${f:t}; b=${n//./_}
  pkill -x Luce; sleep 0.3
  before=$(ls $DIAG 2>/dev/null | grep -c '^Luce')
  $APP $f --info --seconds 7 --seek-test 2.5:0.5 > $OUT/$b.log 2>&1 &
  p=$!
  verdict=ok; code=-; cpu=-; note=
  for i in {1..120}; do kill -0 $p 2>/dev/null || break; sleep 0.1; done   # 12 s
  if kill -0 $p 2>/dev/null; then
    cpu=$(ps -o %cpu= -p $p | tr -d ' ')
    wid=$(scripts/winpick Luce "${n}" 2>/dev/null)
    [[ -n $wid ]] && screencapture -x -o -l$wid $OUT/$b.png
    verdict=alive; (( ${cpu%.*} > 50 )) && verdict=spin
    kill $p; sleep 0.5; kill -0 $p 2>/dev/null && { kill -9 $p; note="needed SIGKILL"; }
    wait $p 2>/dev/null
  else
    wait $p; code=$?
    (( code > 128 )) && { verdict=crash; note="signal $((code-128))"; }
  fi
  sleep 0.3
  after=$(ls $DIAG 2>/dev/null | grep -c '^Luce')
  (( after > before )) && { verdict=crash; note="$note crash report: $(ls -t $DIAG | grep '^Luce' | head -1)"; }
  err=$(grep -iE 'error|fail|错误|失败|recover|打不开' $OUT/$b.log | grep -v '^ ' | head -2 | tr '\n' ' ' | cut -c1-160)
  print -r -- "$n"$'\t'"$verdict"$'\t'"$code"$'\t'"$cpu"$'\t'"$note $err" >> $TSV
  echo "$verdict  $n  $note"
done
echo "OUT=$OUT"
