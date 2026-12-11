#!/bin/zsh
# 编译原型。依赖 Homebrew 的 ffmpeg (brew install ffmpeg pkg-config)。
set -e
cd "${0:A:h}"
export PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig
CFLAGS=$(pkg-config --cflags libavformat libavcodec libavutil libswresample dovi)
LIBS=$(pkg-config --libs libavformat libavcodec libavutil libswresample dovi)
swiftc -O -swift-version 5 \
  -import-objc-header bridge.h \
  -Xcc ${=CFLAGS} ${=LIBS} \
  -framework AppKit -framework AVFoundation -framework CoreMedia \
  Demuxer.swift AudioDecoder.swift SubtitleDecoder.swift main.swift -o PlayerProto
echo "OK: $(pwd)/PlayerProto"
