#!/bin/zsh
# What opening a network address that fails looks like: 404, login required, credentials in the URL,
# connection refused, unreachable address (timeout). Each case gets a window screenshot.
# Usage: scripts/net_error_test.sh   output: /tmp/net_error/<case>.png and <case>.log
set -u
cd "${0:A:h}/.."
OUT=/tmp/net_error; rm -rf $OUT; mkdir -p $OUT
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
shot() { osascript -e 'tell application "System Events" to set frontmost of (first process whose name is "Luce") to true' 2>/dev/null
         id=$(scripts/winid Luce); [[ -n $id ]] && screencapture -x -l $id /tmp/_s.png && sips -Z 900 /tmp/_s.png --out $OUT/$1.png >/dev/null; }

python3 scripts/http_test_server.py testsuite/real --port 8780 > $OUT/server_plain.log 2>&1 &
S1=$!
python3 scripts/http_test_server.py testsuite/real --port 8781 --auth demo:secret > $OUT/server_auth.log 2>&1 &
S2=$!
sleep 1

run() {   # run <name> <url> <wait seconds before screenshot>
  local t0=$(date +%s)
  $APP "$2" --seconds 8 > $OUT/$1.log 2>&1 &
  local pid=$!
  sleep $3; shot $1
  kill $pid 2>/dev/null; wait $pid 2>/dev/null
  echo "$1: screenshot at ${3}s" >> $OUT/summary.txt
}
run 404        "http://127.0.0.1:8780/nope.mkv" 4
run auth_none  "http://127.0.0.1:8781/R-F1-HDR10_jellyfin.mkv" 4
run auth_ok    "http://demo:secret@127.0.0.1:8781/R-F1-HDR10_jellyfin.mkv" 5
run refused    "http://127.0.0.1:1/x.mkv" 4
run timeout    "http://10.255.255.1/x.mkv" 34
kill $S1 $S2
echo done >> $OUT/summary.txt
