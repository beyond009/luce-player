#!/bin/bash
# Whole-system power test (no admin rights needed)
# Source: AppleSmartBattery's PowerTelemetryData (the battery controller's total-power reading, covering screen, SoC, media engine and memory)
#   AccumulatedSystemLoad / SystemLoadAccumulatorCount update about every 60 s, adding about one sample per second each time,
#   so the difference between two updates divided by the difference in sample count = exact average power (mW) over that span.
# Method: for each (player, file): open and play, warm up 10 s, wait for the next update, then measure 2 full update cycles (~120 s).
#   Also records the CPU time actually used during the window by the player process and by the system video decode service (VTDecoderXPCService).
#   system_busy% = whole-machine CPU busy % averaged over the window (out of 100%), to tell whether a run was disturbed by background work.
#   When idle it should be in the single digits; much higher means something else was busy and the run should be repeated.
# Usage: scripts/power_bench.sh [player...]   default: hdr qt infuse iina vlc elmedia
# Output: testsuite/power/results.tsv
# Notes: keep screen brightness fixed and avoid using the computer during the test; each run takes about 3 minutes.

cd "$(dirname "$0")/.."
ROOT=$PWD
OUT=testsuite/power/results.tsv
HDRAPP="$ROOT/App/build/Build/Products/Release/Luce.app"
FILES=(R-F5-DV81_4min.mp4 R-F4-DV5_4min.mp4 R-C4-AV1_4min.mp4)
PLAYERS=(${@:-hdr qt infuse iina vlc elmedia})

app_of() { case $1 in hdr) echo "$HDRAPP";; qt) echo "QuickTime Player";; infuse) echo Infuse;; iina) echo IINA;;
                      vlc) echo VLC;; elmedia) echo "Elmedia Player";; esac; }
proc_of() { case $1 in hdr) echo Luce;; qt) echo "QuickTime Player";; infuse) echo Infuse;; iina) echo IINA;;
                       vlc) echo VLC;; elmedia) echo "Elmedia Player";; esac; }

telemetry() {  # print "AccumulatedSystemLoad SystemLoadAccumulatorCount"
  ioreg -rw0 -c AppleSmartBattery | grep -oE '"AccumulatedSystemLoad"=[0-9]+|"SystemLoadAccumulatorCount"=[0-9]+' \
    | cut -d= -f2 | tr '\n' ' '
}
wait_update() {  # wait until the accumulator count changes (up to 90 s), then print the new value
  local start; start=$(telemetry | cut -d' ' -f2)
  for i in $(seq 1 180); do
    local t; t=$(telemetry)
    [[ $(echo $t | cut -d' ' -f2) != "$start" ]] && { echo "$t"; return; }
    sleep 0.5
  done
  echo "$(telemetry)"
}
cputime() {  # cumulative CPU time of a process (seconds); 0 if it does not exist
  local pid=$1
  [[ -z $pid ]] && { echo 0; return; }
  ps -o time= -p "$pid" 2>/dev/null | awk -F: '{ if (NF==3) print $1*3600+$2*60+$3; else if (NF==2) print $1*60+$2; else print 0 }'
}
vtpid() { pgrep -x VTDecoderXPCService | head -1; }
TOPLOG=$(mktemp -t power_top)

measure() {  # measure 2 update cycles: print avg_mW, seconds, player CPU %, decode service CPU %
  local pid=$1
  local a; a=$(wait_update)
  local p0 v0 vp; p0=$(cputime "$pid"); vp=$(vtpid); v0=$(cputime "$vp")
  # whole-machine CPU busy %: average over the window from top (second sample = average across the interval)
  top -l 2 -s 110 -n 0 > "$TOPLOG" 2>/dev/null &
  local toppid=$!
  local s0=$SECONDS
  wait_update >/dev/null
  local b; b=$(wait_update)
  local dt=$((SECONDS - s0))
  local p1 v1; p1=$(cputime "$pid"); v1=$(cputime "$(vtpid)")
  wait $toppid 2>/dev/null
  local busy; busy=$(grep "CPU usage" "$TOPLOG" | tail -1 | awk '{ gsub("%",""); print 100-$7 }')
  [[ $(vtpid) != "$vp" ]] && v1=$v0   # decode service restarted: do not count it
  set -- $a $b
  python3 -c "
acc=$3-$1; n=$4-$2; dt=max($dt,1)
pc=($p1-$p0)/dt*100; vc=($v1-$v0)/dt*100
print(f'{acc/n:.0f}\t{dt}\t{pc:.1f}\t{vc:.1f}\t${busy:-NA}')"
}

mkdir -p testsuite/power
[[ -f $OUT ]] || printf "time\tplayer\tfile\tavg_mW\tseconds\tplayer_cpu%%\tvtdecoder_cpu%%\tsystem_busy%%\n" > $OUT
defaults delete io.github.d0d0d9.Luce resumePositions 2>/dev/null

echo "Baseline (idle)…"
printf "%s\tidle\t-\t%s\n" "$(date +%H:%M)" "$(measure '')" | tee -a $OUT

for p in "${PLAYERS[@]}"; do
  for f in "${FILES[@]}"; do
    echo "$p $f …"
    open -a "$(app_of $p)" "testsuite/power/$f" || { echo "OPEN_FAIL"; continue; }
    sleep 3
    [[ $p == qt ]] && osascript -e 'tell application "QuickTime Player" to play document 1' >/dev/null 2>&1
    sleep 10
    pid=$(pgrep -x "$(proc_of $p)" | head -1)
    if [[ -z $pid ]]; then printf "%s\t%s\t%s\tNOT_RUNNING\n" "$(date +%H:%M)" $p $f | tee -a $OUT; continue; fi
    printf "%s\t%s\t%s\t%s\n" "$(date +%H:%M)" $p $f "$(measure $pid)" | tee -a $OUT
    osascript -e "tell application \"$(proc_of $p)\" to quit" >/dev/null 2>&1 &
    for i in 1 2 3 4 5; do pgrep -x "$(proc_of $p)" >/dev/null || break; sleep 1; done
    pkill -x "$(proc_of $p)" 2>/dev/null
    sleep 5
  done
done

echo "Baseline (idle, at the end)…"
printf "%s\tidle\t-\t%s\n" "$(date +%H:%M)" "$(measure '')" | tee -a $OUT
echo DONE
