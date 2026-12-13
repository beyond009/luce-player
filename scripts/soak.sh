#!/bin/zsh
# Soak test: long playback and many files in a row, sampling memory footprint and open files.
# A leak shows as steady growth after the warm-up. Only the process this script starts is measured or stopped.
# Usage: scripts/soak.sh [minutes]   (default 15; needs testsuite/real and testsuite/formats). PHASE=long or PHASE=many runs one part
# Records: testsuite/records/<date>-soak/
cd "${0:A:h}/.."
MIN=${1:-15}
APP=${APP:-App/build/Build/Products/Release/Luce.app/Contents/MacOS/Luce}
OUT=testsuite/records/$(date +%Y%m%d-%H%M)-soak; mkdir -p $OUT
T=testsuite/soak; mkdir -p $T
[[ -f $T/long_dv81.mkv ]] || ffmpeg -v error -y -stream_loop 30 -i testsuite/real/R-F5-DV81_jellyfin.mkv -map 0 -c copy $T/long_dv81.mkv
fail=0

# sample PID LOG: every 10 s, "seconds footprintMB openFiles threads"
sample() {
  local pid=$1 log=$2 t0=$SECONDS
  while kill -0 $pid 2>/dev/null; do
    local fp=$(/usr/bin/footprint -p $pid 2>/dev/null | sed -n 's/.*Footprint: \([0-9.]*\) \([KMG]B\).*/\1 \2/p' | head -1)
    local mb=${fp% *}; [[ $fp == *GB ]] && mb=$((mb * 1024)); [[ $fp == *KB ]] && mb=0
    local fds=$(lsof -p $pid 2>/dev/null | wc -l | tr -d ' ')
    local th=$(ps -M -p $pid 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
    [[ -n $mb ]] && echo "$((SECONDS - t0)) $mb $fds $th" >> $log
    sleep 10
  done
}

# judge NAME LOG: compares the lowest values of the first and last third after the warm-up. Memory swings with what
# is on screen (a 4K HDR file holds far more than an SD one), so the floor is what shows a leak
judge() {
  local name=$1 log=$2
  python3 - "$name" "$log" <<'PY' || fail=1
import sys
name, log = sys.argv[1], sys.argv[2]
rows = [list(map(float, l.split())) for l in open(log) if l.strip()]
rows = [r for r in rows if r[0] >= 60]
if len(rows) < 9:
    print(f"{name}: too few samples ({len(rows)})"); sys.exit(1)
n = len(rows) // 3
first, last = rows[:n], rows[-n:]
lo = lambda rs, k: min(r[k] for r in rs)
mem, fds, ths = (lo(last, k) - lo(first, k) for k in (1, 2, 3))
mins = (rows[-1][0] - rows[0][0]) / 60
peak = max(r[1] for r in rows)
ok = mem < 100 and fds < 10 and ths < 10
print(f"{name}: {mins:.1f} min, footprint floor {lo(first, 1):.0f} → {lo(last, 1):.0f} MB ({mem:+.0f}, peak {peak:.0f}), "
      f"open files {lo(first, 2):.0f} → {lo(last, 2):.0f}, threads {lo(first, 3):.0f} → {lo(last, 3):.0f}  {'ok' if ok else 'GROWING'}")
sys.exit(0 if ok else 1)
PY
}

# 1. One long file, with a seek every few minutes like a viewer would
if [[ ${PHASE:-long} == long ]]; then
echo "== long playback ($MIN min)"
acts=(); for ((m = 3; m < MIN; m += 3)); do acts+=(--do seekForward@$((m * 60)) --do seekBackward@$((m * 60 + 20))); done
$APP -AppleLanguages '(en)' --info --seconds $((MIN * 60)) $acts $T/long_dv81.mkv > $OUT/long.log 2>&1 < /dev/null &
pid=$!; sample $pid $OUT/long.samples & wait $pid; echo "   exit $?"
judge long $OUT/long.samples
fi

# 2. Many files in a row: a folder of short clips played through (open, play, close, next)
if [[ ${PHASE:-many} == many ]]; then
echo "== many files"
F=$T/many; rm -rf $F; mkdir -p $F; i=0
for r in 1 2 3 4 5; do for c in testsuite/formats/{v_hevc.ts,v_av1.mkv,v_mpeg4.avi,v_vp9.webm,h_hevc10_pq_sei.mkv,s_srt.mkv,s_dual.mkv,a_truehd71.mkv,a_dts51.mkv,v_interlaced_h264.ts,v_rotate90.mp4}; do
  [[ -f $c ]] || continue
  ln -s ${c:A} $F/$(printf %03d $i)_${c:t}; (( i++ ))
done; done
$APP -AppleLanguages '(en)' --seconds $((i * 5 + 30)) $F/000_* > $OUT/many.log 2>&1 < /dev/null &
pid=$!; sample $pid $OUT/many.samples & wait $pid; echo "   exit $?  ($i files)"
judge many $OUT/many.samples
fi

echo "soak finished (fail $fail)  OUT=$OUT"
exit $fail
