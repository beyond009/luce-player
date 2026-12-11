#!/bin/zsh
# 用指定播放器打开文件, 等待开始播放, 采样 CPU 占用。窗口保留在前台供截图。
# 用法: scripts/playrun.sh <qt|iina|infuse|elmedia|vlc> <文件> [等待秒数]
#       scripts/playrun.sh quit <qt|iina|infuse|elmedia|vlc>
set -u
typeset -A APP PROC
APP=(qt "QuickTime Player" iina IINA infuse Infuse elmedia "Elmedia Player" vlc VLC)
PROC=(qt "QuickTime Player" iina IINA infuse Infuse elmedia "Elmedia Player" vlc VLC)

if [[ $1 == quit ]]; then
  osascript -e "tell application \"${APP[$2]}\" to quit" >/dev/null 2>&1 &
  for i in 1 2 3 4; do pgrep -x "${PROC[$2]}" >/dev/null || exit 0; sleep 1; done
  pkill -x "${PROC[$2]}" 2>/dev/null  # 退出卡住 (例如弹出确认框) 时强制结束
  sleep 1
  exit 0
fi

key=$1; file=$2; wait_s=${3:-5}
app=${APP[$key]}
open -a "$app" "$file" || { echo "OPEN_FAIL"; exit 1; }
sleep 2
if [[ $key == qt ]]; then
  osascript -e 'tell application "QuickTime Player" to activate' \
            -e 'tell application "QuickTime Player" to play document 1' >/dev/null 2>&1 \
    || echo "QT_PLAY_FAIL"
fi
sleep $wait_s
pid=$(pgrep -x "${PROC[$key]}" | head -1)
if [[ -z $pid ]]; then echo "NOT_RUNNING"; exit 1; fi
if [[ ${4:-} == nocpu ]]; then echo "app=$app pid=$pid"; exit 0; fi
# 播放器进程 + 系统视频解码服务的 CPU (top 采样 3 秒, 取最后一次)
cpu=$(top -l 4 -s 1 -pid $pid -stats cpu | tail -1 | tr -d ' ')
vt=$(top -l 4 -s 1 -stats command,cpu | awk '/VTDecoderXPCSer/ {v=$NF} END {print v+0}')
echo "app=$app pid=$pid cpu=${cpu}% vtdecoder=${vt}%"
