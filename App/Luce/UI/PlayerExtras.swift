// Player window extras: aspect ratio, Picture in Picture, audio output device, float on top, A-B loop, frame stepping.
// Kept in a separate file; the player window controller has only a few call sites (didOpen / closeMedia / periodic refresh).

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

    // MARK: Open / close

    /// Called after a new file opens: new video layer, new audio renderer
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

    /// Periodic refresh (a few times a second): keeps the PiP play/pause button in step with the actual state
    func tick() {
        guard let pip, pip.isPictureInPictureActive, let e = owner?.engine else { return }
        if lastPaused != !e.playing {
            lastPaused = !e.playing
            pip.invalidatePlaybackState()
        }
    }

    // MARK: A-B loop

    private(set) var loopA: Double?
    private(set) var loopB: Double?
    private var loopTimer: Timer?

    /// First press sets A, the second sets B and starts looping, the third cancels
    func cycleLoop() {
        guard let o = owner, let e = o.engine, e.canSeek else { return }
        let t = e.currentTime
        if loopA == nil {
            loopA = t
            o.playerView.showToast(String(localized: "A 点: \(formatTime(t)), 再按一次设 B 点"))
        } else if loopB == nil, let a = loopA {
            guard t > a + 0.5 else {   // B before A: treat it as the new A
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
        lastStep = nil   // Changing files / closing also clears the frame-step record
        loopTimer?.invalidate()
        loopTimer = nil
        loopA = nil
        loopB = nil
    }

    private func checkLoop() {
        guard let a = loopA, let b = loopB, let e = owner?.engine, e.playing else { return }
        // Only passing B matters; if the user jumps before A, play from there and return to A at B
        if e.currentTime >= b { e.seek(to: a) }
    }

    // MARK: Frame stepping

    private var lastStep: (frame: Double, target: Double)?

    /// Pauses and steps one frame forward / back (time from the frame rate; decodes from the nearest keyframe to that frame)
    func stepFrame(_ dir: Int) {
        guard let o = owner, let e = o.engine, let d = o.demuxer, !d.audioOnly, e.canSeek else { return }
        if e.playing { e.setPlaying(false) }
        let fps = d.info.fps > 1 ? d.info.fps : 24
        // First snap to the frame grid (the grid starts at the first frame's time; TS often has an offset of less than a frame),
        // then aim 1/4 frame before that frame: a seek drops frames earlier than the target, and rounding that puts the target just after the frame time would skip one frame too many.
        // Variable-frame-rate files (phone recordings) can only step roughly one frame
        let dur = 1 / fps
        let phase = d.videoStart.truncatingRemainder(dividingBy: dur)
        // Current frame: if still where the last step left it, use the recorded frame number; otherwise (just paused, clock between two frames) the frame on screen
        let t0 = e.currentTime
        let cur: Double
        if let last = lastStep, abs(last.target - t0) < 0.0005 { cur = last.frame }
        else { cur = ((t0 - phase) * fps + 0.01).rounded(.down) }
        let frame = max(0, cur + Double(dir))
        let target = max(0, phase + (frame - 0.25) / fps)
        e.seek(to: target)
        lastStep = (frame, e.currentTime)
        let t = phase + frame / fps   // Show that frame's time (not the seek target 1/4 frame earlier)
        let stamp = formatTime(t) + String(format: ".%02d", Int((t * 100).rounded()) % 100)
        o.playerView.showToast(String(localized: "逐帧 \(stamp)"))
    }

    // MARK: Aspect ratio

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
            w.resizeIncrements = NSSize(width: 1, height: 1)   // Release the window's aspect lock; the picture is cropped with the window
        } else if !w.styleMask.contains(.fullScreen) {
            // Resize the window to the new ratio, keeping the width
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

    // MARK: Picture in Picture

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
            // isPictureInPicturePossible is still false right after creation; start once it becomes true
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

    // MARK: Audio output device

    static let deviceKey = "audioOutputDevice"   // Device UID; none = follow the system

    struct OutputDevice { let uid: String; let name: String }

    /// All devices on this Mac that can output sound
    static func outputDevices() -> [OutputDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [OutputDevice] = []
        for id in ids {
            // Only those with output channels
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

    /// If the chosen device is unplugged, follow the system (the saved choice is kept and used again when it returns)
    func applyAudioDevice() {
        guard let r = owner?.engine?.audioRenderer else { return }
        let want = UserDefaults.standard.string(forKey: Self.deviceKey)
        let uid = want.flatMap { w in Self.outputDevices().contains { $0.uid == w } ? w : nil }
        if r.audioOutputDeviceUniqueID != uid { r.audioOutputDeviceUniqueID = uid }
    }

    // MARK: Float on top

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

// MARK: Picture in Picture callbacks

/// PiP callbacks are not guaranteed on the main thread: run directly if on it, otherwise hop to it synchronously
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
            // Live / unknown duration: infinite, PiP shows no progress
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
