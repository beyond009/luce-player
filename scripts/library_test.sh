#!/bin/zsh
# Library end-to-end test: in a temporary library directory (your real library is untouched), add testsuite/library,
# wait for scanning and probing, then screenshot the library window and dump the database contents.
# Usage: scripts/library_test.sh [seconds to wait, default 25]   output: /tmp/libtest/{app.log,items.txt,*.png}
set -u
cd "${0:A:h}/.."
OUT=/tmp/libtest; rm -rf $OUT; mkdir -p $OUT/db
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
WAIT=${1:-25}; shift 2>/dev/null   # extra args go to the app, e.g. --library-open 黑客帝国
LUCE_LIBRARY_DIR=$OUT/db $APP --library-add "$PWD/testsuite/library" --seconds $((WAIT + 4)) "$@" > $OUT/app.log 2>&1 &
P=$!
sleep $WAIT
osascript -e 'tell application "System Events" to set frontmost of (first process whose name is "Luce") to true' 2>/dev/null
sleep 0.5
caffeinate -u -t 1
id=$(scripts/winid_title Luce 片库); [[ -n $id ]] && screencapture -x -o -l $id $OUT/home.png
wait $P
sqlite3 -header -column $OUT/db/library.sqlite \
  "SELECT kind, title, year, season AS s, episode AS e, hdr, dv, width||'x'||height AS res, round(duration,1) AS dur, audio, thumb IS NOT NULL AS th, probe_error FROM items ORDER BY kind, title, s, e" > $OUT/items.txt
cat $OUT/items.txt
ls $OUT/db/thumbs | wc -l
