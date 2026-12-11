// 播放窗口的附加功能: 画面比例、画中画、音频输出设备、窗口置顶、A-B 循环、逐帧。
// 单独放一个文件, 播放窗口控制器里只留几个调用点 (didOpen / closeMedia / 定时刷新)。

import AppKit
import AVKit
import CoreAudio

@MainActor
final class PlayerExtras: NSObject {
    private weak var owner: PlayerWindowController?
    private var pip: AVPictureInPictureController?
    private var pipObservation: NSKeyValueObservation?
    private var lastPaused: Bool?

    init(_ owner: PlayerWindowController) { self.owner = owner }

    // MARK: 打开 / 关闭

    /// 打开新文件后调用: 新的视频图层、新的音频渲染器
    func didOpen() {
        guard let o = owner else { return }
        stopPiP()
        pip = nil
        clearLoop()
        o.playerView.aspectMode = .auto
        applyAudioDevice()
        applyFloat()
    }

    func didClose() {
        stopPiP()
        pip = nil
        clearLoop()
    }

    /// 定时刷新 (约每秒几次): 画中画里的播放/暂停按钮跟上实际状态
    func tick() {
        guard let pip, pip.isPictureInPictureActive, let e = owner?.engine else { return }
        if lastPaused != !e.playing {
            lastPaused = !e.playing
            pip.invalidatePlaybackState()
        }
    }

    // MARK: A-B 循环

    private(set) var loopA: Double?
    private(set) var loopB: Double?
    private var loopTimer: Timer?

    /// 按一次设 A 点, 再按设 B 点并开始循环, 第三次取消
    func cycleLoop() {
        guard let o = owner, let e = o.engine, e.canSeek else { return }
        let t = e.currentTime
        if loopA == nil {
            loopA = t
            o.playerView.showToast(String(localized: "A 点: \(formatTime(t)), 再按一次设 B 点"))
        } else if loopB == nil, let a = loopA {
            guard t > a + 0.5 else {   // B 点在 A 点前面: 把它当新的 A 点
                loopA = t
                o.playerView.showToast(String(localized: "A 点: \(formatTime(t)), 再按一次设 B 点"))
                return
            }
            loopB = t
            o.playerView.showToast(String(localized: "A-B 循环: \(formatTime(a)) – \(formatTime(t))"))
            e.seek(to: a)
            loopTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkLoop() }
            }
        } else {
            clearLoop()
            o.playerView.showToast(String(localized: "取消 A-B 循环"))
        }
    }

    var loopActive: Bool { loopA != nil }

    private func clearLoop() {
        lastStep = nil   // 换文件 / 关闭时一起清掉逐帧记录
        loopTimer?.invalidate()
        loopTimer = nil
        loopA = nil
        loopB = nil
    }

    private func checkLoop() {
        guard let a = loopA, let b = loopB, let e = owner?.engine, e.playing else { return }
        // 只管播过 B 点; 用户手动跳到 A 点前面就从那里播, 到 B 点再回 A 点
        if e.currentTime >= b { e.seek(to: a) }
    }

    // MARK: 逐帧

    private var lastStep: (frame: Double, target: Double)?

    /// 暂停并前进 / 后退一帧 (按帧率算时间, 从最近的关键帧解码到那一帧)
    func stepFrame(_ dir: Int) {
        guard let o = owner, let e = o.engine, let d = o.demuxer, !d.audioOnly, e.canSeek else { return }
        if e.playing { e.setPlaying(false) }
        let fps = d.info.fps > 1 ? d.info.fps : 24
        // 先对齐到帧网格 (网格从第一帧的时间起算, TS 常有不到一帧的偏移),
        // 目标取那一帧之前 1/4 帧: 跳转会丢掉早于目标时间的帧, 浮点误差让目标略晚于帧时间时会多跳一帧。
        // 可变帧率的文件 (手机录的) 只能做到大致一帧
        let dur = 1 / fps
        let phase = d.videoStart.truncatingRemainder(dividingBy: dur)
        // 当前帧: 还停在上次逐帧的位置就用记下的帧号; 否则 (刚暂停, 时钟停在两帧之间) 取画面上正在显示的那一帧
        let t0 = e.currentTime
        let cur: Double
        if let last = lastStep, abs(last.target - t0) < 0.0005 { cur = last.frame }
        else { cur = ((t0 - phase) * fps + 0.01).rounded(.down) }
        let frame = max(0, cur + Double(dir))
        let target = max(0, phase + (frame - 0.25) / fps)
        e.seek(to: target)
        lastStep = (frame, e.currentTime)
        let t = phase + frame / fps   // 显示那一帧的时间 (不是提前 1/4 帧的跳转目标)
        let stamp = formatTime(t) + String(format: ".%02d", Int((t * 100).rounded()) % 100)
        o.playerView.showToast(String(localized: "逐帧 \(stamp)"))
    }

    // MARK: 画面比例

    func makeAspectMenu() -> NSMenu {
        let m = NSMenu()
        let cur = owner?.playerView.aspectMode ?? .auto
        for mode in AspectMode.allCases {
            if mode == .fill { m.addItem(.separator()) }
            let it = NSMenuItem(title: mode.title, action: #selector(aspectChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = mode.rawValue
            it.state = mode == cur ? .on : .off
            m.addItem(it)
        }
        return m
    }

    @objc private func aspectChosen(_ sender: NSMenuItem) {
        guard let mode = AspectMode(rawValue: sender.tag) else { return }
        setAspect(mode)
    }

    func cycleAspect() {
        guard let cur = owner?.playerView.aspectMode else { return }
        let all = AspectMode.allCases
        setAspect(all[(all.firstIndex(of: cur)! + 1) % all.count])
    }

    private func setAspect(_ mode: AspectMode) {
        guard let o = owner, o.engine != nil, let w = o.window else { return }
        let v = o.playerView
        v.aspectMode = mode
        if mode == .fill {
            w.resizeIncrements = NSSize(width: 1, height: 1)   // 解除窗口比例锁定, 画面随窗口裁切
        } else if !w.styleMask.contains(.fullScreen) {
            // 窗口改成新比例, 宽度不变
            let a = v.pictureAspect
            w.contentAspectRatio = a
            var r = w.contentRect(forFrameRect: w.frame)
            let h = (r.width * a.height / a.width).rounded()
            r.origin.y += r.height - h
            r.size.height = h
            w.setFrame(w.frameRect(forContentRect: r), display: true, animate: true)
        }
        var msg = String(localized: "画面比例: \(mode.title)")
        if mode == .auto, let d = o.demuxer, d.info.sar != 1 || d.info.rotation != 0 {
            let s = d.info.displaySize
            msg += " (\(Int(s.width.rounded()))×\(Int(s.height.rounded())))"
        }
        v.showToast(msg)
    }

    // MARK: 画中画

    var pipPossible: Bool { AVPictureInPictureController.isPictureInPictureSupported() && owner?.engine?.hasVideo == true }
    var pipActive: Bool { pip?.isPictureInPictureActive ?? false }

    func togglePiP() {
        guard let o = owner, o.engine?.hasVideo == true else { return }
        if let pip, pip.isPictureInPictureActive { pip.stopPictureInPicture(); return }
        if pip == nil {
            let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: o.playerView.videoLayer, playbackDelegate: self)
            let c = AVPictureInPictureController(contentSource: src)
            c.delegate = self
            pip = c
            // 刚建好时 isPictureInPicturePossible 还是 false, 变成 true 再开始
            pipObservation = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
                guard c.isPictureInPicturePossible else { return }
                DispatchQueue.main.async {
                    self?.pipObservation = nil
                    if !c.isPictureInPictureActive { c.startPictureInPicture() }
                }
            }
            return
        }
        pip?.startPictureInPicture()
    }

    private func stopPiP() {
        pipObservation = nil
        if let pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
    }

    // MARK: 音频输出设备

    static let deviceKey = "audioOutputDevice"   // 设备 UID; 没有 = 跟随系统

    struct OutputDevice { let uid: String; let name: String }

    /// 本机所有能输出声音的设备
    static func outputDevices() -> [OutputDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [OutputDevice] = []
        for id in ids {
            // 有输出声道的才算
            var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var ss: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &sa, 0, nil, &ss) == noErr, ss > 0 else { continue }
            guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName) else { continue }
            out.append(OutputDevice(uid: uid, name: name))
        }
        return out
    }

    private static func stringProperty(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let s else { return nil }
        return s.takeRetainedValue() as String
    }

    func makeDeviceMenu() -> NSMenu {
        let m = NSMenu()
        let cur = UserDefaults.standard.string(forKey: Self.deviceKey)
        let sys = NSMenuItem(title: String(localized: "跟随系统设置"), action: #selector(deviceChosen(_:)), keyEquivalent: "")
        sys.target = self
        sys.state = cur == nil ? .on : .off
        m.addItem(sys)
        m.addItem(.separator())
        for d in Self.outputDevices() {
            let it = NSMenuItem(title: d.name, action: #selector(deviceChosen(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = d.uid
            it.state = d.uid == cur ? .on : .off
            m.addItem(it)
        }
        return m
    }

    @objc private func deviceChosen(_ sender: NSMenuItem) {
        let uid = sender.representedObject as? String
        UserDefaults.standard.set(uid, forKey: Self.deviceKey)
        applyAudioDevice()
        owner?.playerView.showToast(String(localized: "声音输出: \(uid == nil ? String(localized: "跟随系统") : sender.title)"))
    }

    /// 选的设备拔掉了就跟随系统 (不改保存的选择, 插回来继续用)
    func applyAudioDevice() {
        guard let r = owner?.engine?.audioRenderer else { return }
        let want = UserDefaults.standard.string(forKey: Self.deviceKey)
        let uid = want.flatMap { w in Self.outputDevices().contains { $0.uid == w } ? w : nil }
        if r.audioOutputDeviceUniqueID != uid { r.audioOutputDeviceUniqueID = uid }
    }

    // MARK: 窗口置顶

    static let floatKey = "playerFloatOnTop"
    var floatOnTop: Bool { UserDefaults.standard.bool(forKey: Self.floatKey) }

    func toggleFloat() {
        UserDefaults.standard.set(!floatOnTop, forKey: Self.floatKey)
        applyFloat()
        owner?.playerView.showToast(floatOnTop ? String(localized: "窗口置顶") : String(localized: "取消置顶"))
    }

    func applyFloat() {
        owner?.window?.level = floatOnTop ? .floating : .normal
    }
}

// MARK: 画中画回调

/// 画中画回调不保证在主线程: 在主线程就直接执行, 否则同步切到主线程
private func onMain<T>(_ f: @MainActor () -> T) -> T {
    if Thread.isMainThread { return MainActor.assumeIsolated(f) }
    return DispatchQueue.main.sync { MainActor.assumeIsolated(f) }
}

extension PlayerExtras: AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        onMain { owner?.engine?.setPlaying(playing) }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        onMain {
            let d = owner?.engine?.duration ?? 0
            // 直播 / 不知道时长: 无限长, 画中画不显示进度
            return d > 0 ? CMTimeRange(start: .zero, duration: CMTime(seconds: d, preferredTimescale: 600))
                         : CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        onMain { !(owner?.engine?.playing ?? false) }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                                completion: @escaping () -> Void) {
        onMain {
            if let e = owner?.engine { e.seek(to: max(0, min(e.duration, e.currentTime + skipInterval.seconds))) }
        }
        completion()
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        onMain { owner?.playerView.showToast(String(localized: "画中画")) }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        onMain { owner?.playerView.showToast(String(localized: "画中画打不开: \(error.localizedDescription)")) }
    }
}
