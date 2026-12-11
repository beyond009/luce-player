#!/bin/zsh
# Jellyfin / Emby source test (needs scripts/media_servers.sh up): in a temporary library (your real library is untouched),
# log in to both test servers, wait for sync, dump the synced items and screenshot the library window.
# Usage: scripts/server_test.sh [seconds, default 20] [extra app args...]   output: /tmp/srvtest/{app.log,items.txt,lib.png}
set -u
cd "${0:A:h}/.."
OUT=/tmp/srvtest; rm -rf $OUT; mkdir -p $OUT/db
APP=App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce
WAIT=${1:-20}; shift 2>/dev/null
LUCE_SERVER_PW=test LUCE_LIBRARY_DIR=$OUT/db $APP --server-add 127.0.0.1:18096 test --server-add http://127.0.0.1:18097 test \
  --seconds $((WAIT + 3)) "$@" > $OUT/app.log 2>&1 &
P=$!
sleep $WAIT
caffeinate -u -t 2
id=$(scripts/winid_title Luce 片库); [[ -n $id ]] && screencapture -x -l $id $OUT/lib.png
wait $P
sqlite3 -header -column $OUT/db/library.sqlite "SELECT f.id AS f, kind, title, year, season AS s, episode AS e, episode_name AS ep, hdr, dv,
  width||'x'||height AS res, round(duration,1) AS dur, audio, image IS NOT NULL AS img, series_image IS NOT NULL AS simg, remote_file
  FROM items i JOIN folders f ON f.id = i.folder_id ORDER BY f.id, kind, title, s, e" > $OUT/items.txt
grep -E "^\[server\]|error|失败" $OUT/app.log
cat $OUT/items.txt
