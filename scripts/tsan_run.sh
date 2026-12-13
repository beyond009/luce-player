#!/bin/zsh
# Thread Sanitizer run: build Luce with -enableThreadSanitizer and drive it through scripted sessions
# (seeks, frame steps, speed, track switching, A-B loop, next file, damaged input). Data races are printed by TSan
# into each session's log. Usage: scripts/tsan_run.sh   Records: testsuite/records/<date>-tsan/
cd "${0:A:h}/.."
DD=/tmp/luce-tsan
if [[ $1 != --no-build ]]; then
  (cd App && xcodebuild -project Luce.xcodeproj -scheme Luce -configuration Debug -derivedDataPath $DD -enableThreadSanitizer YES build -quiet) || exit 1
fi
APP=$DD/Build/Products/Debug/Luce.app/Contents/MacOS/Luce
OUT=testsuite/records/$(date +%Y%m%d-%H%M)-tsan; mkdir -p $OUT
export TSAN_OPTIONS="halt_on_error=0 second_deadlock_stack=1"
run() {   # name file seconds actions...
  local name=$1 f=$2 secs=$3; shift 3
  [[ -n $ONLY && $name != $ONLY ]] && return   # ONLY=dual_subs scripts/tsan_run.sh --no-build: one session
  local args=() a; while (( $# )); do a=$1; shift   # "--opt value" passes through, anything else is a --do action
    if [[ $a == --* ]]; then args+=($a $1); shift; else args+=(--do $a); fi; done
  # Only this build's own process is touched: a Luce the user is watching keeps running
  echo "== $name"
  $APP $f --info --seconds $secs $args > $OUT/$name.log 2>&1
  echo "   exit $?  races: $(grep -c 'WARNING: ThreadSanitizer' $OUT/$name.log)"
}
run dv_everything testsuite/real/R-F5-DV81_jellyfin.mkv 24 \
  togglePause@3 togglePause@3.6 seekForward@4.5 seekBackward@5.5 seekForwardLong@6.5 speedUp@7.5 speedUp@8 speedReset@9 \
  stepFrameForward@10 stepFrameForward@10.4 stepFrameBackward@10.8 togglePause@11.5 cycleABLoop@12 cycleABLoop@13.5 \
  cycleABLoop@16 toggleInfo@16.5 toggleInfo@17 volumeDown@17.5 cycleAspect@18 restartFromBeginning@19 playNext@21
run ts_seek_step testsuite/codecs/h264_sdr.ts 16 \
  seekForward@3 seekBackward@4 stepFrameForward@5 stepFrameForward@5.3 stepFrameBackward@5.6 togglePause@6 \
  seekForward@7 restartFromBeginning@8.5 seekForward@9.5
run tracks testsuite/mixed/lake_mixed.mkv 22 \
  cycleAudio@3 cycleAudio@4.5 cycleAudio@6 cycleAudio@7.5 cycleAudio@9 cycleSubtitle@10 cycleSubtitle@11 cycleSubtitle@12 \
  seekForward@13 audioDelayUp@14 subDelayUp@14.5 resetDelays@15 speedUp@16 cycleAudio@17 speedReset@18 seekBackward@19
# second subtitle: switching it, the main one and seeking while both are on
# a 20 s copy of s_dual.mkv, so the session stays on one file instead of moving on to the next in the folder
D=testsuite/soak/dual_20s.mkv; mkdir -p ${D:h}
[[ -f $D ]] || ffmpeg -v error -y -stream_loop 4 -i testsuite/formats/s_dual.mkv -map 0 -c copy $D
run dual_subs $D 14 --sub 1 --sub2 2 \
  seekForward@2 cycleSecondSubtitle@2.5 cycleSecondSubtitle@3 cycleSecondSubtitle@3.5 cycleSubtitle@4 seekBackward@4.2 \
  cycleSecondSubtitle@5 subDelayUp@5.5 cycleSubtitle@6 cycleSecondSubtitle@6.2 seekForward@6.4 restartFromBeginning@7 \
  cycleSecondSubtitle@8 seekBackward@8.1 cycleSubtitle@9 togglePause@10 cycleSecondSubtitle@10.5 togglePause@11
run truehd_speed testsuite/formats/a_truehd71.mkv 12 speedUp@1.5 speedDown@2.5 speedDown@3 speedReset@3.5 seekBackward@4 audioDelayUp@5
run audio_only testsuite/formats/o_music.flac 10 seekForward@2 seekBackward@3 togglePause@4 togglePause@4.5 restartFromBeginning@5
run damaged testsuite/corrupt/R-F5-DV81_jellyfin__flip.mkv 14 seekForward@3 seekForward@4 seekBackward@6 seekForwardLong@8
grep -h -A14 'WARNING: ThreadSanitizer' $OUT/*.log > $OUT/races.txt
echo "total races: $(grep -c 'WARNING: ThreadSanitizer' $OUT/races.txt)  OUT=$OUT"
