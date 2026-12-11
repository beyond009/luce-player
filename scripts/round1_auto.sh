#!/bin/zsh
# 第一轮自动测试: 每个播放器 × 每个样片, 记录能否打开、CPU 占用, 并截取窗口画面。
# 截图是 SDR 截取, 不能反映 HDR 高光亮度, 只用来看能否播放和颜色是否明显错误。
# 用法: scripts/round1_auto.sh [播放器...]   (默认 qt iina infuse elmedia vlc)
cd "${0:A:h}/.."
T=testsuite
OUT=${OUT:-$T/shots}
mkdir -p $OUT
LOG=$OUT/results.tsv
[[ -f $LOG ]] || print -r -- $'player\tcase\tfile\tresult\tcpu\tvtdecoder\tshot' > $LOG

typeset -A WIN
WIN=(qt "QuickTime Player" iina IINA infuse Infuse elmedia "Elmedia Player" vlc VLC)

# case  QuickTime 用的文件  其他播放器用的文件
CASES=(
  "dv5       real/R-F4-DV5_jellyfin_dvh1.mp4     real/R-F4-DV5_jellyfin.mkv"
  "dv5neg    real/R-F4-DV5_jellyfin_hvc1.mp4     -"
  "dv81      real/R-F5-DV81_jellyfin_hvc1.mp4    real/R-F5-DV81_jellyfin.mkv"
  "dv84      real/R-F6-DV84_jellyfin_hvc1.mp4    real/R-F6-DV84_jellyfin.mkv"
  "hdr10     real/R-F1-HDR10_jellyfin.mp4        real/R-F1-HDR10_jellyfin.mkv"
  "av1       real/R-C4-AV1-HDR10_jellyfin.mp4    real/R-C4-AV1-HDR10_jellyfin.mkv"
  "hdr10p    real/R-F3-HDR10plus_ff-lake.mp4     real/R-F3-HDR10plus_ff-lake.mkv"
  "syn_gray  F1-HDR10_gray.mp4                   F1-HDR10_gray.mkv"
  "syn_dvcol F5-DV81_color_hvc1.mp4              F5-DV81_color.mkv"
  "syn_sync  F5-DV81_avsync_hvc1.mp4             F5-DV81_avsync.mkv"
)

players=(${@:-qt iina infuse elmedia vlc})
for p in $players; do
  for c in $CASES; do
    parts=(${=c}); name=$parts[1]
    f=$parts[3]; [[ $p == qt ]] && f=$parts[2]
    [[ $f == - ]] && continue
    print -n "$p $name ... "
    out=$(scripts/playrun.sh $p "$T/$f" 3 nocpu 2>&1)
    res=ok
    [[ $out == *NOT_RUNNING* || $out == *OPEN_FAIL* ]] && res=fail
    [[ $out == *QT_PLAY_FAIL* ]] && res=play_fail
    shot=""
    wid=$(scripts/winid "$WIN[$p]" 2>/dev/null)
    if [[ -n $wid ]]; then
      png=$OUT/${p}_${name}.png
      screencapture -x -o -l $wid $png 2>/dev/null && \
        sips -s format jpeg -s formatOptions 75 -Z 1000 $png --out ${png:r}.jpg >/dev/null 2>&1 && rm -f $png && shot=${png:r:t}.jpg
    fi
    # 截图之后再采样 CPU (10 秒的合成片此时可能已播完, CPU 只对 30 秒以上的样片有意义)
    cpu=""; vt=""
    pid=$(pgrep -x "$WIN[$p]" | head -1)
    if [[ -n $pid ]]; then
      cpu=$(top -l 4 -s 1 -pid $pid -stats cpu | tail -1 | tr -d ' ')
    fi
    print -r -- "$p	$name	$f	$res	$cpu	$vt	$shot" >> $LOG
    print "$res cpu=$cpu vt=$vt"
    scripts/playrun.sh quit $p
  done
done
