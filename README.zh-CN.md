<div align="center">

<img src="docs/assets/icon.png" width="128" alt="Luce 图标">

# Luce

**Luce Player 是一个免费、开源的 macOS 播放器，HDR 和杜比视界都能正确播放，包括 MKV 里的。**

[![Release](https://img.shields.io/github/v/release/beyond009/luce-player?include_prereleases&style=flat-square&label=release)](https://github.com/beyond009/luce-player/releases)
[![Downloads](https://img.shields.io/github/downloads/beyond009/luce-player/total?style=flat-square)](https://github.com/beyond009/luce-player/releases)
[![Platform](https://img.shields.io/badge/macOS-14%2B%20·%20Apple%20silicon-black?style=flat-square&logo=apple)](#安装)
[![License](https://img.shields.io/github/license/beyond009/luce-player?style=flat-square)](LICENSE)

[**下载**](https://github.com/beyond009/luce-player/releases) · [官网](https://luce.d0d0d9.org/) · [设计理念](#设计理念) · [格式支持](docs/formats.md) · [性能](docs/performance.md) · [播放器对比](docs/comparison.md) · [English](README.md)

<img src="docs/assets/screenshot.png" width="760" alt="Luce 播放一段 4K 杜比视界 8.1 的海上日落视频，信息面板已打开">

</div>

Luce 用 FFmpeg 打开文件，视频交给苹果自己的显示管线（`AVSampleBufferDisplayLayer`）。硬件解码、HDR/EDR 映射和杜比视界处理都由 macOS 完成，效果和 QuickTime 一样。不同的是，QuickTime 打不开的 MKV、TS/M2TS、AVI、WebM 等格式，Luce 也能播。

- **MKV 和 UHD 蓝光里的杜比视界**：Profile 5、8.1、8.4；Profile 7 实时转成 8.1，原盘文件夹和 `.iso` 也一样。
- **系统级 HDR**：HDR10、HLG、HDR10+ 用满屏幕的 EDR 亮度余量。
- **省电**：播放 4K60 杜比视界只占单核 6–7% 的 CPU，整机功耗和 QuickTime 相当。
- **体积小**：安装后约 25 MB，下载约 13 MB。IINA、VLC、Infuse 需要 150–320 MB。
- **完整的片库**：本地和 NAS 文件夹、Jellyfin 和 Emby、TMDB 海报、继续观看。
- **在真实 app 里测试**：36 种格式扫测、38 个损坏文件、Thread Sanitizer 和功耗对比，见[测试](#测试)。

> [!NOTE]
> Luce 还处于早期阶段（0.1）。作者每天在 M3 Max MacBook Pro 上使用，但发布版还没有签名和公证，安装方法见[安装](#安装)。

## 为什么做这个

在 XDR 屏的 Mac 上，现有的免费播放器放 MKV 里的杜比视界都会出错。同一段 Profile 5 片段的对比：

<p align="center"><img src="docs/assets/dv-p5-compare.jpg" width="820" alt="杜比视界 Profile 5：Luce 显示正确的紫色，IINA、VLC、Elmedia 偏青"></p>

| | Luce | QuickTime | Infuse | IINA 1.5.2 | VLC 3.0.24 | Elmedia 8.3 |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| 杜比视界 Profile 5 颜色正确 | ✅ | ✅ 仅 MP4 | ✅ | ❌ 偏青 | ❌ 偏青 | ❌ 偏青 |
| 能打开 MKV | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ |
| 播放器 CPU，4K60 DV P5 | **约 7%** | 约 7% | 约 13% | 约 40% | 约 26% | 约 119% |
| 安装后体积 | **25 MB** | 系统自带 | 322 MB | 202 MB | 154 MB | 224 MB |
| 免费且开源 | ✅ | — | ❌ | ✅ | ✅ | ❌ |

很多流媒体片源都是 Profile 5。如果播放器把它当普通视频解码，画面就会偏青绿色，看不到原本的颜色。CPU 只统计播放器自身进程（100% = 一个核心），接近 100% 说明在用软件解码。体积是安装后的 `.app` 大小（Infuse 为 8.5.12，其余版本同上表）。测试方法和完整结果见 [docs/comparison.md](docs/comparison.md) 和 [docs/performance.md](docs/performance.md)（英文）。

## 设计理念

Luce 的取舍来自下面几条原则。它们说明了 Luce 做什么，也说明了它不做什么。

**画面由 macOS 渲染。** Luce 没有自己的视频着色器，也没有自己的色调映射。解码、HDR/EDR 映射和杜比视界处理都交给 QuickTime 和"TV"app 用的同一条系统管线，所以画面和苹果的参考效果一致，也会随 macOS 更新而改进。Luce 的工作在这条管线之前：把每个文件正确地描述给系统，具体包括：
- Profile 5 标成 `dvh1`；
- Profile 7 改写成 8.1；
- 只存在于码流里的 HDR10 元数据补交给系统；
- 没有标记的文件按合理的默认值处理。

把工作交给专用硬件，也是 Luce 的功耗和 QuickTime 相当、体积小的原因：它不带自己的渲染引擎，打包的 FFmpeg 也只保留播放需要的部分，没有编码器、封装器，滤镜也只有去隔行一个。

**按文件原样播放。** 不做 AI 超分辨率、SDR 转 HDR、补帧、锐化或色彩"增强"。Luce 对画面的少数处理，都是为了还原它本来的样子：去隔行、非方形像素和旋转。

**只做播放器，不做平台。** 没有账号、广告、订阅、付费功能和数据收集，也没有闭源核心：Luce 全部以 GPL 开源。片库只管理你自己的文件和你自己的 Jellyfin、Emby 服务器，Luce 不内置任何片源。

**用系统自己的东西。** 网络共享的登录和钥匙串、"正在播放"和媒体键、画中画、输出设备，都用系统自带的界面和接口。只有对播放有用的功能才会加，不为了功能列表更长而加。

**用数据说话。** 本文中的对比、CPU 和功耗数据以及格式覆盖，都来自本仓库里的脚本，任何人都可以重新跑一遍。

## 安装

**系统要求**：Apple 芯片的 Mac（M1 及以后），macOS 14 Sonoma 或更新版本。要看到 HDR 效果，需要 HDR 屏幕（内置 XDR 屏或外接 HDR 显示器）；普通屏幕上系统会自动映射成 SDR。

**用 Homebrew 安装：**

```sh
brew install --cask beyond009/tap/luce
```

安装源在 [beyond009/homebrew-tap](https://github.com/beyond009/homebrew-tap)，每次发版都会更新。安装后会自动清除隔离标记，Luce 可以直接打开；以后用 `brew upgrade --cask luce` 更新。

**手动安装：**

1. 从 [Releases](https://github.com/beyond009/luce-player/releases) 下载 `Luce-x.y.z.dmg`，把 Luce 拖进"应用程序"。
2. 发布版还没有经过公证，第一次打开会被 macOS 拦下。先打开一次，然后到 **系统设置 → 隐私与安全性**，点 **仍要打开**。也可以在终端运行：

   ```sh
   xattr -dr com.apple.quarantine /Applications/Luce.app
   ```

想自己编译，见[从源码编译](#从源码编译)。

## 性能

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/cpu-dark.svg">
  <img src="docs/assets/cpu-light.svg" width="416" alt="4K 60 fps HDR 播放时播放器的 CPU 占用。杜比视界 8.1：Luce 5.6%、QuickTime 6.0%、Infuse 11.6%、IINA 40.6%。杜比视界 5：Luce 6.6%、QuickTime 7.2%、Infuse 12.7%、IINA 40.3%。HDR10 AV1：Luce 5.7%、QuickTime 6.3%、Infuse 46.4%、IINA 37.1%。">
</picture>
</p>

解码和 HDR 显示都交给了 macOS，所以 Luce 的开销和 QuickTime 差不多。下表是各播放器循环播放同一段 4K 60 fps 片段时，从电池读到的整机功耗：

| 片源 | Luce | QuickTime | Infuse 8.5 | IINA 1.5.2 |
|---|:-:|:-:|:-:|:-:|
| 杜比视界 8.1，HEVC | **26.6 W** | 27.2 W | 26.7 W | —¹ |
| 杜比视界 5，HEVC | **25.7 W** | 25.4 W | 27.7 W | 25.7 W |
| HDR10，AV1（硬件解码） | **21.0 W** | 20.6 W | 22.0 W | —¹ |

同一台 Mac 空闲时是 20.7–22.1 W，1.5 W 以内的差别属于误差。¹ 这两次电池返回的读数无效。

- **杜比视界 Profile 7**（UHD 蓝光）实时转成 8.1：CPU 1–2%。同一个文件 Infuse 约 44%。
- **软件解码也不费电**：36 个格式小样片，不管走硬件还是软件解码，CPU 都在 2–6%。
- **多声道 TrueHD**：把解码出的 PCM 合并成大块之后，CPU 从 105% 降到约 12%。

测试机是 MacBook Pro M3 Max（macOS 26.5.2，用电池供电），工具是 [`scripts/power_bench.sh`](scripts/power_bench.sh)：预热 10 秒，每轮测约 2 分钟，读的是电池自己的功耗遥测，不需要 sudo。详见 [docs/performance.md](docs/performance.md)（英文）。

## 测试

每个功能都在真实的 app 和真实硬件上验证过，不只跑单元测试。测试素材全部由脚本生成，谁都能复现；每次运行都会为每个文件保存截图和信息面板日志。

| 测试 | 覆盖内容 | 最近结果 |
|---|---|---|
| **格式扫测** · [`format_sweep.sh`](scripts/format_sweep.sh) | 36 个样片：18 种视频编码和容器、15 种音频格式、3 种字幕格式 | **36 / 36 正常播放**，CPU 2–6% |
| **损坏文件** · [`corrupt_test.sh`](scripts/corrupt_test.sh) | 38 个文件，分别做了随机改字节、整块清零、截断、破坏文件头，播放中还会跳转 | **0 崩溃、0 卡死**（34 个能播，4 个正常提示打不开） |
| **Thread Sanitizer** · [`tsan_run.sh`](scripts/tsan_run.sh) | 用 TSan 版本跑 6 组脚本：跳转、逐帧、变速、切换音轨字幕、A-B 循环、损坏文件 | **0 处数据竞争** |
| **运行回归** · [`regress.sh`](scripts/regress.sh) | 22 项：编码、杜比视界、字幕、画面比例、画中画、自动下一个、纯音频 | 每项保存截图和日志 |
| **引擎无界面测试** · [`App/Tests`](App/Tests) | 用真实引擎和 FFmpeg 测解码路径选择、色彩范围、关键帧跳转、PCM 合并、字幕标签、GBK 字幕；另有 28 个文件名解析用例 | 通过 |
| **HDR / 杜比视界测试图** · [`gen_testsuite.py`](scripts/gen_testsuite.py)、[`make_p7.sh`](scripts/make_p7.sh) | 最高 10000 尼特的灰阶、色卡、音画同步，HDR10 / HLG / 杜比视界 5、8.1、8.4 以及 Profile 7 FEL/MEL | 在 XDR 屏上人工核对 |
| **网络故障** · [`net_outage_test.sh`](scripts/net_outage_test.sh)、[`net_error_test.sh`](scripts/net_error_test.sh) | 本地 HTTP 服务器模拟 Range、限速、断线、鉴权、卡顿和 HTTP 错误 | 能恢复、能重连 |
| **媒体服务器** · [`media_servers.sh`](scripts/media_servers.sh)、[`server_test.sh`](scripts/server_test.sh) | 本地 Jellyfin 和 Emby：浏览、播放、进度同步 | 通过 |
| **功耗** · [`power_bench.sh`](scripts/power_bench.sh) | 和 QuickTime、Infuse、IINA 对比整机功耗 | 见[性能](#性能) |

播放器支持 `--info`、`--seconds N`、`--do 动作@秒数` 等参数，方便脚本测试。素材怎么生成、每项怎么跑，见 [docs/development.md](docs/development.md#testing)（英文）。

## 功能

<table>
<tr><td valign="top" width="50%">

### 画面
- **杜比视界**：Profile 5、8.1、8.4。Profile 7（UHD 蓝光）用 libdovi 实时转成 8.1，CPU 只占 1–2%。
- **HDR10、HLG、HDR10+**：用满 EDR 亮度余量。
- **硬件解码**：HEVC、H.264，以及 M3 及以后芯片上的 AV1。
- **软件解码**：H.264 10-bit、VP9、M1/M2 上的 AV1（dav1d）、MPEG-2、VC-1/WMV、ProRes 等交给 FFmpeg，HDR 输出和硬件解码完全一样。
- **自动纠正画面**：非方形像素（DVD、HDV）和手机视频的旋转。
- **去隔行**：DVD、电视录像用 bwdif 去隔行，输出双倍帧率（25i → 50p）。
- **画面比例**：16:9、4:3、1.85、2.35，或裁切填满。

</td><td valign="top" width="50%">

### 声音
- **多声道 PCM**：最高 7.1，声道布局正确。
- **直通**：AC3、E-AC3（含全景声）原样交给系统。
- **解码**：TrueHD、DTS、FLAC 等。
- **输出设备**：可以单独选择，会记住。

### 字幕
- **ASS/SSA**：用 libass 完整渲染特效和字体。
- **SRT、WebVTT、MP4 内嵌字幕**：支持斜体和粗体。
- **图形字幕**：PGS（蓝光）、VobSub（DVD）。
- **样式可调**：大小、颜色、阴影/描边/底框、位置。大小和位置对 PGS、VobSub 同样有效，播放中可用 <kbd>⌥</kbd> 快捷键调整。
- **双字幕**：可以再选一条文字字幕（内嵌或外挂）显示在主字幕上方，大小、颜色、延迟单独设置，两条字幕不会重叠。
- **不刺眼**：按 SDR 白色亮度绘制，叠在 HDR 画面上不会过亮。
- **自动加载**外挂字幕，非 UTF-8 中文按 GB18030 读取；首选语言能区分简繁。

</td></tr>
<tr><td valign="top">

### 播放
- **续播**：从上次的位置继续。
- **精确到帧的跳转**（TS/M2TS 也一样），可以逐帧前进或后退。
- **A-B 循环、章节**，倍速 0.5–2 倍（音调不变）。
- **音频延迟、字幕延迟。**
- **自动下一个**：同文件夹的下一个文件，或片库里的下一集。
- **画中画**、窗口置顶、全屏。
- **截图**：原始分辨率，可带字幕，存成文件或拷贝到剪贴板。HDR 画面可以转成 SDR 的 PNG，也可以保留为 HDR 的 HEIC；杜比视界 Profile 5 的颜色同样正确。
- **媒体键**和控制中心"正在播放"（带封面）。
- **进度条预览图**（本地文件）。
- **触控板和滚轮：**上下滚动调音量，左右滚动快进快退，双指捏合缩放窗口。
- **音量最高 200%**，用于声音偏小的片源（超过 100% 时 AC3 / E-AC3 改为解码，不再直通）。
- **信息面板**（`I`）：解码方式、HDR 格式、EDR 余量、缓冲。

</td><td valign="top">

### 片库 <sub>（⌘L）</sub>
- **片源**：本地、外接硬盘和 NAS 文件夹（蓝光原盘 BDMV 文件夹和 `.iso` 镜像各算作一部电影）（自动列出局域网里的 SMB 服务器），以及 Jellyfin、Emby 服务器，播放进度会同步回服务器，服务器上的外挂字幕也会加载。
- **TMDB 信息**：海报、简介和剧集信息，语言跟随界面，可以手动重新匹配。
- **自动更新**：片库窗口开着时，本地文件夹里的新文件几秒内就会出现；网络共享和服务器每 15 分钟检查一次。
- **浏览**：继续观看、筛选（观看状态、HDR/杜比视界、分辨率）和排序。

### 网络
- **http(s)、ftp、rtsp、rtmp、HLS** 以及 `smb://` 共享（通过系统挂载，可用钥匙串登录）。
- **大缓冲**：预读最多 60 秒或 400 MB，断线后自动重连。
- **直播流。**

### 界面语言
英文、简体中文、繁体中文。

</td></tr>
</table>

## 快捷键

打开本地文件：<kbd>⌘</kbd><kbd>O</kbd>、把文件拖到窗口或 Dock 图标上，或在访达里用"打开方式"。<kbd>⇧</kbd><kbd>⌘</kbd><kbd>O</kbd> 打开网络地址，<kbd>⌘</kbd><kbd>L</kbd> 打开片库。

<details>
<summary>全部快捷键</summary>

| 按键 | 功能 |
|---|---|
| <kbd>空格</kbd> | 播放 / 暂停 |
| <kbd>←</kbd> <kbd>→</kbd> | 后退 / 前进 10 秒（步长可改）；按住 <kbd>⇧</kbd> 为 1 分钟 |
| <kbd>↑</kbd> <kbd>↓</kbd> | 音量 |
| <kbd>.</kbd> <kbd>,</kbd> | 逐帧前进 / 后退 |
| <kbd>L</kbd> | A-B 循环：设 A 点 → 设 B 点 → 取消 |
| <kbd>A</kbd> <kbd>S</kbd> | 切换音轨 / 字幕 |
| <kbd>⇧</kbd><kbd>S</kbd> | 切换第二字幕 |
| <kbd>F</kbd>、双击 | 全屏 |
| 单击画面 | 收起 / 显示控制栏 |
| 拖动控制栏 | 移到别处（双击控制栏放回原处） |
| <kbd>⌘</kbd><kbd>W</kbd> | 关闭窗口（停止播放） |
| <kbd>R</kbd> | 切换画面比例 |
| <kbd>I</kbd> | 信息面板 |
| <kbd>N</kbd> <kbd>P</kbd> | 下一个 / 上一个文件 |
| <kbd>Page Down</kbd> <kbd>Page Up</kbd> | 下一章 / 上一章 |
| <kbd>]</kbd> <kbd>[</kbd> <kbd>\\</kbd> | 加速 / 减速 / 恢复正常速度 |
| <kbd>=</kbd> <kbd>-</kbd> | 音频延迟 ±0.05 秒 |
| <kbd>X</kbd> <kbd>Z</kbd> | 字幕延迟 ±0.1 秒 |
| <kbd>⌥</kbd><kbd>=</kbd> <kbd>⌥</kbd><kbd>-</kbd> | 字幕放大 / 缩小 |
| <kbd>⌥</kbd><kbd>↑</kbd> <kbd>⌥</kbd><kbd>↓</kbd> | 字幕上移 / 下移 |
| <kbd>⌥</kbd><kbd>0</kbd> | 重置字幕大小和位置 |
| <kbd>⌥</kbd><kbd>⌘</kbd><kbd>P</kbd> / <kbd>⌥</kbd><kbd>⌘</kbd><kbd>T</kbd> | 画中画 / 窗口置顶 |
| <kbd>⇧</kbd><kbd>⌘</kbd><kbd>S</kbd> / <kbd>⌃</kbd><kbd>⇧</kbd><kbd>⌘</kbd><kbd>S</kbd> | 截图存成文件 / 拷贝到剪贴板 |

</details>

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
- 只写在码流里（SEI、AV1 元数据）的 HDR10 元数据要补进去，系统解码器自己不会去读；
- 没有色彩标记的视频按 BT.709 或 BT.601 处理，没有标记原色的 PQ / HLG 视频按 BT.2020 处理。

播放引擎在 [`App/Luce/Engine`](App/Luce/Engine)。

## 从源码编译

```sh
# 1. 安装工具（只需一次）。Rust 从 https://rustup.rs 安装
brew install xcodegen meson ninja cargo-c pkg-config
# 2. 编译。第一次会先把 FFmpeg 等依赖库编译到 deps/（约 10 分钟）
App/build.sh
# 3. 运行
open App/build/Build/Products/Release/Luce.app
```

- `scripts/build_deps.sh` 从官方源下载 FFmpeg 9.1（LGPL 版本）、dav1d、libass、FreeType、HarfBuzz、FriBidi 和 libdovi，逐个校验 SHA-256，按 macOS 14 编译。需要代理时，用 `PROXY=http://地址:端口 scripts/build_deps.sh` 运行。
- `App/build.sh` 用 XcodeGen 生成 Xcode 项目，编译出 Release 版并把依赖库打包进 app。运行时不需要 Homebrew。
- 想在 Xcode 里开发：先运行 `cd App && xcodegen generate`，再打开 `Luce.xcodeproj`。

代码结构、测试素材生成和回归测试脚本见 [docs/development.md](docs/development.md)（英文）。

## 常见问题

<details>
<summary><b>片库怎么显示海报？</b></summary>

片库的海报和简介来自 [TMDB](https://www.themoviedb.org/)。[Releases](https://github.com/beyond009/luce-player/releases) 页面上的发布版已经自带 TMDB 令牌，下载就能用。想换成自己的令牌，可以免费申请一个 API 读取令牌（Read Access Token），填到 **设置 → 片库** 里。从源码编译的版本不带令牌，需要在设置里填，或者参照 `TMDBKey.example.swift.txt` 写进 `App/Luce/Support/TMDBKey.swift`（这个文件不会提交到 git）。完全没有令牌时片库也能用，封面会用视频截图代替。
</details>

<details>
<summary><b>Luce 会联网吗？</b></summary>

只连接你指定的地方：你打开的文件和网络地址、你添加的 Jellyfin/Emby 服务器，以及 TMDB（获取片库信息）。没有数据统计。Luce 可以向 GitHub 查询是否有新版本（Luce 菜单 → 检查更新…）。第二次启动时会询问是否自动检查，同意后每天最多查一次，可以在 设置 → 播放 里更改。请求里只带有 app 的版本号。
</details>

<details>
<summary><b>更新后 macOS 为什么问是否允许 Luce 使用钥匙串？</b></summary>

Luce 把 Jellyfin、Emby 的登录令牌存在系统钥匙串里，而不是片库数据库里。发布版还没有用开发者证书签名，macOS 会把每个新版本当作不同的 app，因此第一次读取时会询问一次。选择 **始终允许** 即可，直到下次更新都不会再问。密码不会被保存：历史记录里的网络地址都去掉了密码。
</details>

<details>
<summary><b>为什么只支持 Apple 芯片？</b></summary>

Luce 依赖系统的硬件解码器和 EDR 管线，开发和测试都只在 Apple 芯片上进行，没有 Intel 版本。
</details>

<details>
<summary><b>怎么确认杜比视界生效了？</b></summary>

按 <kbd>I</kbd>。信息面板会显示 HDR 格式（例如 `IPTPQc2 (DV)` 和 `Dolby Vision P5.0`）、是否走系统硬件解码，以及当前的 EDR 余量。
</details>

<details>
<summary><b>怎么报告问题？</b></summary>

在 Luce 里打开出问题的文件，选 **帮助 → 报告问题…**，在打开的页面里直接粘贴：诊断信息已经复制好了。内容是格式、解码路径、HDR 状态和系统信息，不含文件名、路径和网络地址。**复制诊断信息** 也在帮助菜单里和信息面板（<kbd>I</kbd>）下方。如果 Luce 崩溃了，请附上 `~/Library/Logs/DiagnosticReports` 里最新的 `Luce-….ips`。
</details>

<details>
<summary><b>为什么 IINA、Infuse 里的 HDR 看起来更亮？</b></summary>

Luce 把 HDR 的色调映射交给 macOS，所以亮度和 QuickTime、TV app 一样：按母版调色时的样子显示，标准假设在暗室里观看。IINA 等播放器自己渲染 HDR，会把暗部和中间调提亮，我们实测提亮了 2 到 4 倍，在《盗火线》这类调色偏暗的影片上最明显。两种做法都不算错，只是取舍不同。Luce 不做提亮，因为那需要用自己的色调映射替换系统的。测量数据见 [docs/performance.md](docs/performance.md#hdr-brightness)。
</details>

## 已知限制

- **隔行视频走软件解码**（为了去隔行），比硬件解码多占一些 CPU。
- **暂未支持**：在线字幕搜索、ProRes 硬件解码。截图需要 macOS 14.4 或更高版本。
- **Profile 7 FEL**：完整增强层会丢弃，几乎所有播放器都这样处理。
- **图形字幕不能改颜色**：PGS、VobSub 可以缩放和移动，但颜色和描边保持原样。
- **发布版**还没有签名和公证。

更多细节见 [docs/development.md](docs/development.md#known-limitations)（英文）。

## 参与贡献

欢迎提 Issue 和 Pull Request。报告播放问题时，请附上 Mac 型号、macOS 版本，以及这个文件的 <kbd>I</kbd> 信息面板；如果方便，再附一小段样片或 `ffprobe` 输出。

## 致谢

Luce 基于 [FFmpeg](https://ffmpeg.org/)、[dav1d](https://code.videolan.org/videolan/dav1d)、[libass](https://github.com/libass/libass)、[libdovi](https://github.com/quietvoid/dovi_tool)、[FreeType](https://freetype.org/)、[HarfBuzz](https://harfbuzz.github.io/) 和 [FriBidi](https://github.com/fribidi/fribidi) 构建。测试片段来自 Jellyfin 的[测试视频](https://repo.jellyfin.org/test-videos/)（CC BY-SA），上面的 Profile 5 对比图就是其中之一。播放器截图里的视频是用 [`scripts/make_demo_clip.py`](scripts/make_demo_clip.py) 制作的杜比视界 8.1 片段，素材是 Greg Zaal 拍摄的 CC0 全景 HDR 照片 [The Sky Is On Fire](https://polyhaven.com/a/the_sky_is_on_fire)（Poly Haven）。影片信息由 [TMDB](https://www.themoviedb.org/) 提供。

## 许可证

Copyright (C) 2026 d0d0d9

Luce 以 [GNU GPL v3.0](LICENSE) 发布。

打包的第三方库保留各自的许可证：FFmpeg 和 FriBidi 是 LGPL 2.1+，其余是 BSD、MIT、ISC 一类。具体版本和来源见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

本产品使用 TMDB API，但未获得 TMDB 的认可或认证。Dolby、Dolby Vision 和 Dolby Atmos 是杜比实验室的商标。Luce 与杜比、Apple、Jellyfin、Emby 和 TMDB 均无关联。
