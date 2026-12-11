#!/bin/zsh
# Network-playback outage test: start playback over HTTP, stop the server, check that the player gives up
# after 60 s with no progress, bring the server back, then press Space (togglePause) to check that it reconnects.
# Usage: scripts/net_outage_test.sh [port]   output: /tmp/net_outage/{app.log,server.log,*.png,cpu.txt}
set -u
cd "${0:A:h}/.."
PORT=${1:-8772}
OUT=/tmp/net_outage; rm -rf $OUT; mkdir -p $OUT
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
FILE=R-F3-HDR10plus_ff-lake.mkv
shot() { osascript -e 'tell application "System Events" to set frontmost of (first process whose name is "Luce") to true' 2>/dev/null
         id=$(scripts/winid Luce); [[ -n $id ]] && screencapture -x -l $id /tmp/_s.png && sips -Z 1000 /tmp/_s.png --out $OUT/$1.png >/dev/null; }

python3 scripts/http_test_server.py testsuite/real --port $PORT --mbps 90 > $OUT/server.log 2>&1 &
SRV=$!; sleep 1
$APP "http://127.0.0.1:$PORT/$FILE" --seconds 105 --info --do togglePause@92 > $OUT/app.log 2>&1 &
APID=$!
sleep 6; kill $SRV; echo "[t=7] server stopped" >> $OUT/events.txt
sleep 25; shot stuck25; echo "cpu while stalled: $(ps -o %cpu= -p $APID)" > $OUT/cpu.txt
sleep 50; shot gaveup                       # about 82 s
python3 scripts/http_test_server.py testsuite/real --port $PORT --mbps 90 >> $OUT/server.log 2>&1 &
SRV=$!; echo "[t=82] server back" >> $OUT/events.txt
sleep 17; shot retried                      # about 99 s, 7 s after the seek
wait $APID; kill $SRV
echo done >> $OUT/events.txt
