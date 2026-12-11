# Luce

**一个免费、开源的 macOS 播放器，HDR 和杜比视界都能正确播放，包括 MKV 里的。**

[English](README.md) · [格式支持](docs/formats.md) · [性能](docs/performance.md) · [播放器对比](docs/comparison.md) · [许可证](LICENSE)

Luce 用 FFmpeg 打开文件，视频交给苹果自己的显示管线（`AVSampleBufferDisplayLayer`）。硬件解码、HDR/EDR 映射和杜比视界处理都由 macOS 完成，效果和 QuickTime 一样。不同的是，QuickTime 打不开的 MKV、TS/M2TS、AVI、WebM 等格式，Luce 也能播。

> **状态：早期（0.1）。** 作者每天在 M3 Max MacBook Pro 上用，但还没有签名的发布版，需要自己编译（第一次大约 10 分钟）。

## 为什么做这个

在 XDR 屏的 Mac 上，现有的免费播放器放 MKV 里的杜比视界都会出错。我们的对比测试结果：

| | Luce | QuickTime | Infuse | IINA 1.5.2 | VLC 3.0.24 | Elmedia 8.3 |
|---|---|---|---|---|---|---|
| 杜比视界 Profile 5 颜色正确 | ✅ | ✅（仅 MP4） | ✅ | ❌ 偏青 | ❌ 偏青 | ❌ 偏青 |
| 能打开 MKV | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ |
| 免费且开源 | ✅ | — | ❌ | ✅ | ✅ | ❌ |

很多流媒体片源都是 Profile 5。如果播放器把它当普通视频解码，画面就会偏青绿色，看不到原本的颜色。测试方法和完整结果见 [docs/comparison.md](docs/comparison.md)（英文）。

重活都交给了系统，所以 Luce 也很省电。播放 4K60 杜比视界时，整机功耗和 QuickTime 相当；播放器自身进程只占约 6% 的单核 CPU，Infuse 约 12%，IINA 约 40%。详见 [docs/performance.md](docs/performance.md)。

## 功能

**画面**
- **杜比视界**：Profile 5、8.1、8.4。Profile 7（UHD 蓝光）用 libdovi 实时转成 8.1，CPU 只占 1–2%。
- **HDR10、HLG、HDR10+**：用满屏幕的 EDR 亮度余量。
- **硬件解码**：HEVC、H.264，以及 AV1（M3 及以后的芯片）。
- **软件解码**：系统不支持的格式交给 FFmpeg，例如 H.264 10-bit、VP9、M1/M2 上的 AV1（dav1d）、MPEG-2、VC-1/WMV、ProRes 等。HDR 输出和硬件解码时完全一样。
- **自动纠正画面**：非方形像素（DVD、HDV）和手机视频的旋转会自动处理。
- **画面比例**：可以手动指定 16:9、4:3、1.85、2.35，或裁切填满窗口。

**声音**
- **多声道**：PCM 最高 7.1，声道布局正确。
- **直通**：AC3 和 E-AC3（含全景声）原样交给系统。
- **解码**：TrueHD、DTS、FLAC 等其他格式由播放器解码。
- **输出设备**：可以单独选择，会记住。

**字幕**
- **ASS/SSA**：用 libass 完整渲染特效和字体。
- **文本字幕**：SRT、WebVTT、MP4 内嵌字幕，支持斜体和粗体。
- **图形字幕**：PGS（蓝光）、VobSub（DVD）。
- **样式可调**：文本字幕的大小、颜色、阴影/描边/底框和位置都可以改。
- **不刺眼**：字幕按 SDR 白色亮度画，叠在 HDR 画面上不会过亮。
- **自动加载**：视频旁边的外挂字幕会自动加载；不是 UTF-8 的中文字幕按 GB18030 读取。
- **首选语言**：可以设置首选字幕语言，能区分简体和繁体。

**播放**
- **续播**：从上次的位置继续。
- **跳转**：精确到帧，TS/M2TS 也一样。可以逐帧前进或后退。
- **循环、章节与倍速**：A-B 循环、章节跳转，倍速 0.5–2 倍（音调不变）。
- **同步调整**：音频延迟、字幕延迟。
- **自动下一个**：播放同一文件夹的下一个文件，或片库里的下一集。
- **窗口**：画中画、窗口置顶、全屏。
- **系统集成**：媒体键和控制中心"正在播放"（带封面）。
- **诊断面板**：按 `I` 查看解码方式、HDR 格式、EDR 余量、缓冲等信息。

**片库**（类似 Infuse 的浏览界面，⌘L）
- **片源**：本地、外接硬盘和 NAS 文件夹，以及 Jellyfin、Emby 服务器（播放进度会同步回服务器）。
- **TMDB 信息**：海报、简介和剧集信息，语言跟随界面。匹配错了可以手动重新匹配或取消匹配。
- **浏览**：
  - "继续观看"；
  - 筛选：观看状态、HDR/杜比视界、分辨率；
  - 排序：最近添加、片名、年份、最近观看。

**网络**
- **协议**：http(s)、ftp、rtsp、rtmp、HLS 直链，以及 `smb://` 共享（通过系统挂载，可以用钥匙串登录）。
- **缓冲**：预读最多 60 秒或 400 MB，断线后自动重连。
- **直播流**：可以播放，但不能拖进度。

**界面语言**：英文、简体中文、繁体中文。

## 系统要求

- Apple 芯片的 Mac（M1 及以后），不支持 Intel Mac。
- macOS 14 Sonoma 或更新版本。开发和测试都在 macOS 26 上进行。
- 要看到 HDR 效果，需要 HDR 屏幕（内置 XDR 屏或外接 HDR 显示器）。普通屏幕上系统会自动映射成 SDR。

## 编译

```sh
# 1. 安装工具（只需一次）。Rust 从 https://rustup.rs 安装
brew install xcodegen meson ninja cargo-c pkg-config
# 2. 编译。第一次会先把 FFmpeg 等依赖库编译到 deps/（约 10 分钟）
App/build.sh
# 3. 运行
open App/build/Build/Products/Release/Luce.app
```

- `scripts/build_deps.sh` 从官方源下载 FFmpeg 9.1（LGPL 版本）、dav1d、libass、FreeType、HarfBuzz、FriBidi 和 libdovi，逐个校验 SHA-256，按 macOS 14 编译。下载需要代理时，用 `PROXY=http://地址:端口 scripts/build_deps.sh` 运行。
- `App/build.sh` 用 XcodeGen 生成 Xcode 项目，编译出 Release 版并把依赖库打包进 app。运行时不需要 Homebrew。
- 想在 Xcode 里开发：先运行 `cd App && xcodegen generate`，再打开 `Luce.xcodeproj`。

**TMDB（可选）。** 片库的海报和简介来自 [TMDB](https://www.themoviedb.org/)。免费申请一个 API 读取令牌（Read Access Token），然后二选一：
- 填到 **设置 → 片库** 里；
- 或者参照 `TMDBKey.example.swift.txt`，写进 `App/Luce/Support/TMDBKey.swift`（这个文件不会提交到 git）。

不填令牌片库也能用，封面会用视频截图代替。

## 使用

- **打开本地文件**：⌘O、把文件拖到窗口或 Dock 图标上，或者在访达里用"打开方式"。
- **打开网络地址**：⇧⌘O。
- **打开片库**：⌘L。

| 按键 | 功能 |
|---|---|
| 空格 | 播放 / 暂停 |
| ← / → | 后退 / 前进 10 秒（步长可在设置里改）；按住 ⇧ 为 1 分钟 |
| ↑ / ↓ | 音量 |
| `.` / `,` | 逐帧前进 / 后退 |
| L | A-B 循环：设置 A 点 → 设置 B 点 → 取消 |
| A / S | 切换音轨 / 字幕 |
| F、双击 | 全屏 |
| R | 切换画面比例 |
| I | 信息面板 |
| N / P | 下一个 / 上一个文件 |
| Page Down / Page Up | 下一章 / 上一章 |
| `]` / `[` / `\` | 加速 / 减速 / 恢复正常速度 |
| `=` / `-` | 音频延迟 ±0.05 秒 |
| X / Z | 字幕延迟 ±0.1 秒 |
| ⌥⌘P / ⌥⌘T | 画中画 / 窗口置顶 |

开发说明（代码结构、测试参数、脚本）见 [docs/development.md](docs/development.md)（英文）。

## 工作原理

```
文件 / 网址 ─► FFmpeg 解封装 ─┬─ HEVC · H.264 · AV1 ──────────► VideoToolbox 硬件解码 ─┐
                              ├─ 其他视频 ─► FFmpeg 解码 ─► NV12 / P010 帧 ─────────┤
                              │                                                     ▼
                              │                              AVSampleBufferDisplayLayer
                              │                             （系统 HDR · EDR · 杜比视界）
                              ├─ 音频 ─► 直通或 FFmpeg 解码 ─► AVSampleBufferAudioRenderer
                              └─ 字幕 ─► libass / 文本 / 图形 ─► SDR 叠加层
                                  视频和音频由同一个 AVSampleBufferRenderSynchronizer 同步
```

主要的功夫花在构造 macOS 能接受的格式描述上：
- Profile 5 必须标成 `dvh1`，而且不能写色彩信息，否则系统会当 SDR 解码；
- Profile 7 的 RPU 要逐帧改写成 8.1；
- TS 流的参数集要做转换；
- 没有色彩标记的视频，按 BT.709 或 BT.601 处理。

播放引擎在 [`App/Luce/Engine`](App/Luce/Engine)。

## 已知限制

- **不去隔行**：自带的 FFmpeg 没有编译 libavfilter，隔行视频会原样显示。
- **暂未支持**：截图、在线字幕搜索、ProRes 硬件解码。
- **Profile 7 FEL**：完整增强层会丢弃，几乎所有播放器都这样处理。
- **图形字幕不能缩放**：PGS、VobSub 只能按原样显示。
- **没有发布版**：还没有签名和公证的版本，自己编译的 app 只能在自己的 Mac 上用。

## 测试

测试素材不在仓库里，用下面的脚本生成：

```sh
python3 scripts/gen_testsuite.py   # HDR / 杜比视界测试图
scripts/make_formats.sh            # 36 个编码 / 容器 / 字幕小样片
scripts/make_codecs.sh; scripts/make_p7.sh
```

生成脚本需要 Homebrew 版的 `ffmpeg`。真实 HDR 片段来自 Jellyfin 的[测试视频](https://repo.jellyfin.org/test-videos/)（CC BY-SA）。

| 脚本 | 测试内容 |
|---|---|
| `scripts/format_sweep.sh` | 逐个播放格式样片，保存截图、信息面板和 CPU 占用 |
| `scripts/regress.sh` | 22 项运行测试：编码、杜比视界、字幕、画面比例、画中画、自动下一个 |
| `scripts/power_bench.sh` | 整机功耗，并和其他播放器对比 |
| `scripts/net_outage_test.sh`、`net_error_test.sh` | 网络卡顿、重连、HTTP 错误（配合 `http_test_server.py`） |
| `scripts/library_test.sh`、`App/Tests/run.sh` | 片库扫描、文件名解析 |

自动化测试时，播放器可以加这些参数：`--do 动作@秒数`、`--info`、`--seconds N`。

## 目录结构

| 路径 | 内容 |
|---|---|
| `App/Luce/Engine` | 解封装、解码、音频、字幕、播放引擎 |
| `App/Luce/UI` | 播放窗口、控制条、设置、正在播放 |
| `App/Luce/Library` | 片库、TMDB、Jellyfin/Emby、SQLite 存储 |
| `scripts/` | 依赖编译、测试素材生成、测试脚本 |
| `docs/` | 播放器对比、格式支持、性能、开发说明 |

## 参与贡献

欢迎提 Issue 和 Pull Request。报告问题时，请附上 Mac 型号、macOS 版本，以及这个文件的 `I` 信息面板截图；如果方便，再附一小段样片或 `ffprobe` 输出。

## 许可证

Copyright (C) 2026 d0d0d9

Luce 以 [GNU GPL v3.0](LICENSE) 发布。

打包的第三方库保留各自的许可证：FFmpeg 和 FriBidi 是 LGPL 2.1+，其余是 BSD、MIT、ISC 一类。具体版本和来源见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

本产品使用 TMDB API，但未经 TMDB 认可或认证。Dolby、Dolby Vision、Dolby Atmos 是杜比实验室的商标。Luce 与杜比、苹果、Jellyfin、Emby、TMDB 均无关联。
