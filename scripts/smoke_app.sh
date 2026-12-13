#!/bin/zsh
# Plays a few format samples in the built app and checks that each one opens and reaches the renderers.
# Usage: scripts/smoke_app.sh <Luce.app> [testsuite/formats]
# CI runs this on older macOS versions with the app built on the newest one, to catch missing symbols,
# API differences and crashes that only show up there. It does not judge the picture.
set -uo pipefail
APP=${1:?usage: scripts/smoke_app.sh <Luce.app> [formats dir]}
DIR=${2:-${0:A:h}/../testsuite/formats}
BIN=$APP/Contents/MacOS/Luce
[[ -x $BIN ]] || { print -u2 "no app at $APP"; exit 2 }

# HDR10 HEVC (hardware path), HEVC in TS (Annex-B), HEVC with in-band parameter sets, AV1, MPEG-4 Part 2
# (software path), interlaced H.264 (deinterlacer), rotation, text subtitles, TrueHD 7.1 (audio only)
CLIPS=(h_hevc10_pq_sei.mkv v_hevc.ts v_hevc_inband.mkv v_av1.mkv v_mpeg4.avi v_interlaced_h264.ts v_rotate90.mp4
       s_srt.mkv a_truehd71.mkv)
fail=0
for c in $CLIPS; do
  f=$DIR/$c
  if [[ ! -f $f ]]; then print "MISSING  $c"; fail=1; continue; fi
  # A run that does not quit by itself within 40 s counts as a hang (macOS has no timeout command)
  log=$(mktemp)
  # Auto-advance off: a 4 s clip that ends before the 5 s are up would move on to the next file in the folder
  "$BIN" -AppleLanguages '(en)' -autoPlayNext NO --info --seconds 5 "$f" > $log 2>&1 &
  pid=$!
  for _ in {1..80}; do kill -0 $pid 2>/dev/null || break; sleep 0.5; done
  if kill -0 $pid 2>/dev/null; then kill -9 $pid; print "hung: killed after 40 s" >> $log; fi
  wait $pid; code=$?
  out=$(<$log); rm -f $log
  video=$(print -r -- "$out" | sed -nE 's/.*Enqueued +video ([0-9]+) frames.*/\1/p' | tail -1)
  audio=$(print -r -- "$out" | sed -nE 's/.*audio ([0-9]+) blocks.*/\1/p' | tail -1)
  decode=$(print -r -- "$out" | sed -nE 's/^ *Decode +(.*) +Render.*/\1/p' | tail -1)
  ok=1
  (( code == 0 )) || ok=0
  [[ $out == *"[info]"* ]] || ok=0
  if [[ $c == a_* ]]; then (( ${audio:-0} > 0 )) || ok=0; else (( ${video:-0} > 0 )) || ok=0; fi
  # A blocked main thread is reported but does not fail the run: CI machines are slow and shared
  print -r -- "$out" | grep '^\[hang\]' | sed "s/^/warning  $c  /"
  if (( ok )); then
    print "ok       $c  (video ${video:-0} frames, audio ${audio:-0} blocks; $decode)"
  else
    print "FAILED   $c  (exit $code, video ${video:-0} frames, audio ${audio:-0} blocks)"
    print -r -- "$out" | tail -25 | sed 's/^/    /'
    fail=1
  fi
  print -r -- "$out" | grep -F "[fallback]" | sed 's/^/    /'
done

# Second subtitle: Chinese as the main subtitle, English as the second, both shown in the info panel
if [[ -f $DIR/s_dual.mkv ]]; then
  out=$("$BIN" -AppleLanguages '(en)' -autoPlayNext NO --info --seconds 3 --sub 1 --sub2 2 "$DIR/s_dual.mkv" 2>&1 < /dev/null)
  line=$(print -r -- "$out" | grep -m1 '^ *Subtitles')
  if [[ $line == *"[chi]"*"second"*"[eng]"* ]]; then print "ok       second subtitle  ($line)"
  else print "FAILED   second subtitle  (${line:-no info panel})"; fail=1; fi
else
  print "MISSING  s_dual.mkv"; fail=1
fi

# Auto-advance past a file that can't be played: episode 2 is a data disc image, so 1 is followed by 3, without an alert
if [[ -f $DIR/s_srt.mkv && -f $DIR/s_dual.mkv ]]; then
  adv=$(mktemp -d); mkdir -p $adv/src && print x > $adv/src/setup.exe
  cp $DIR/s_srt.mkv "$adv/Show S01E01.mkv"; cp $DIR/s_dual.mkv "$adv/Show S01E03.mkv"
  hdiutil makehybrid -quiet -udf -o "$adv/Show S01E02.iso" $adv/src
  out=$("$BIN" -AppleLanguages '(en)' --info --seconds 10 "$adv/Show S01E01.mkv" 2>&1 < /dev/null)
  folder=$(print -r -- "$out" | sed -nE 's/.*Folder ([0-9]+\/[0-9]+).*/\1/p' | tail -1)
  if [[ $out == *"[advance] skipped"* && $folder == 3/3 ]]; then print "ok       auto-advance skips an unplayable file"
  else print "FAILED   auto-advance skips an unplayable file  (folder ${folder:-?})"; fail=1; fi
  rm -rf $adv
fi

# "Copy Diagnostics" on one file. It writes to the clipboard, so only in CI (GitHub sets CI=true)
if [[ -n ${CI:-} && -f $DIR/h_hevc10_pq_sei.mkv ]]; then
  pbcopy < /dev/null
  "$BIN" -AppleLanguages '(en)' --seconds 5 --do copyDiagnostics@3 "$DIR/h_hevc10_pq_sei.mkv" > /dev/null 2>&1
  report=$(pbpaste)
  if [[ $report == "Luce diagnostics"* && $report == *"Streams"* && $report == *hevc* && $report != *h_hevc10_pq_sei* ]]; then
    print "ok       Copy Diagnostics"
  else
    print "FAILED   Copy Diagnostics"; fail=1
  fi
  print -r -- "$report" | sed 's/^/    /'
fi
print "smoke test finished (exit $fail)"
exit $fail
