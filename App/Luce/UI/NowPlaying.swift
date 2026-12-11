// 系统"正在播放"和媒体键: 控制中心 / 菜单栏里显示片名、封面、进度,
// 键盘上的 播放/暂停、上一首、下一首 和 AirPods / 耳机按键都能控制播放器。
// 播放窗口控制器里只有三个调用点: didOpen、closeMedia、定时刷新。

import AppKit
import MediaPlayer

@MainActor
final class NowPlaying {
    private weak var owner: PlayerWindowController?
    private var registered = false
    private var info: [String: Any] = [:]
    private var lastPlaying: Bool?
    private var lastRate: Float = 1
    private var lastReport: (time: Double, at: CFAbsoluteTime) = (0, 0)

    init(_ owner: PlayerWindowController) { self.owner = owner }

    // MARK: 打开 / 关闭

    func didOpen(url: URL, demuxer d: Demuxer) {
        registerCommands()
        let tags = d.tags
        var i: [String: Any] = [:]
        i[MPMediaItemPropertyTitle] = tags["title"] ?? NetSource.title(url)
        if let a = tags["artist"] ?? tags["album_artist"] { i[MPMediaItemPropertyArtist] = a }
        if let a = tags["album"] { i[MPMediaItemPropertyAlbumTitle] = a }
        i[MPNowPlayingInfoPropertyMediaType] = d.audioOnly ? MPNowPlayingInfoMediaType.audio.rawValue
                                                           : MPNowPlayingInfoMediaType.video.rawValue
        i[MPNowPlayingInfoPropertyIsLiveStream] = !(owner?.engine?.canSeek ?? true)
        if let dur = owner?.engine?.duration, dur > 0 { i[MPMediaItemPropertyPlaybackDuration] = dur }
        if let img = d.coverArt.flatMap(NSImage.init(data:)) ?? NSApp.applicationIconImage {
            i[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        info = i
        lastPlaying = nil
        tick()
    }

    func didClose() {
        info = [:]
        lastPlaying = nil
        let c = MPNowPlayingInfoCenter.default()
        c.nowPlayingInfo = nil
        c.playbackState = .stopped
    }

    /// 定时刷新: 系统按播放速度自己推算进度, 这里只在 播放/暂停、速度变化 或 跳转 时更新
    func tick() {
        guard !info.isEmpty, let e = owner?.engine else { return }
        let t = e.currentTime
        let now = CFAbsoluteTimeGetCurrent()
        let expected = lastReport.time + (lastPlaying == true ? Double(lastRate) * (now - lastReport.at) : 0)
        guard lastPlaying != e.playing || lastRate != e.rate || abs(t - expected) > 1.5 else { return }
        lastPlaying = e.playing
        lastRate = e.rate
        lastReport = (t, now)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = t
        info[MPNowPlayingInfoPropertyPlaybackRate] = e.playing ? Double(e.rate) : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        let c = MPNowPlayingInfoCenter.default()
        c.nowPlayingInfo = info
        c.playbackState = e.playing ? .playing : .paused
    }

    // MARK: 媒体键 / 远程命令

    private func registerCommands() {
        guard !registered else { return }
        registered = true
        let cc = MPRemoteCommandCenter.shared()
        func on(_ cmd: MPRemoteCommand, _ f: @escaping @MainActor (PlayerWindowController, MPRemoteCommandEvent) -> Void) {
            cmd.isEnabled = true
            cmd.addTarget { [weak self] ev in
                // 回调不保证在主线程: 切到主线程执行, 立即回复系统
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let o = self?.owner, o.engine != nil else { return }
                        f(o, ev)
                    }
                }
                return .success
            }
        }
        on(cc.playCommand) { o, _ in if !(o.engine?.playing ?? true) { o.togglePause() } }
        on(cc.pauseCommand) { o, _ in o.engine?.setPlaying(false) }
        on(cc.togglePlayPauseCommand) { o, _ in o.togglePause() }
        on(cc.stopCommand) { o, _ in o.engine?.setPlaying(false) }
        on(cc.nextTrackCommand) { o, _ in o.playNext(nil) }
        on(cc.previousTrackCommand) { o, _ in
            // 和音乐播放器一样: 播了几秒后按"上一首"先回到开头
            if let t = o.engine?.currentTime, t > 5 { o.restartFromBeginning(nil) } else { o.playPrevious(nil) }
        }
        cc.skipForwardCommand.preferredIntervals = [NSNumber(value: Prefs.skipSeconds)]
        cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: Prefs.skipSeconds)]
        on(cc.skipForwardCommand) { o, _ in o.seek(by: Prefs.skipSeconds) }
        on(cc.skipBackwardCommand) { o, _ in o.seek(by: -Prefs.skipSeconds) }
        on(cc.changePlaybackPositionCommand) { o, ev in
            guard let p = (ev as? MPChangePlaybackPositionCommandEvent)?.positionTime, let e = o.engine, e.canSeek else { return }
            e.seek(to: p)
        }
    }
}
