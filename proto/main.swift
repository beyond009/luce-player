// HDR / 杜比视界播放技术验证原型
// 视频: FFmpeg 解封装 -> AVSampleBufferDisplayLayer (系统硬件解码 + 原生 HDR/DV 处理)
// 音频: FFmpeg 解码 -> AVSampleBufferAudioRenderer
// 两个渲染器挂在同一个 AVSampleBufferRenderSynchronizer 上, 以音频时钟为准同步。
//
// 用法: PlayerProto <文件> [--seconds N] [--tag hvc1|dvh1] [--seek-test 何时:目标]
//                      [--no-passthrough] [--audio N] [--sub N]   (N 为第几条轨道, 从 1 开始; 0 关闭)
// 快捷键: 空格 播放/暂停, ← → 后退/前进 10 秒, A 切换音轨, S 切换字幕; 拖动进度条跳转

import AppKit
import AVFoundation
import CoreMedia

setvbuf(stdout, nil, _IOLBF, 0)

var argPath: String?
var seconds: Double?
var tagOverride: String?
var seekTest: (at: Double, to: Double)?
var pickAudio: Int?
var pickSub: Int?
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--seconds": seconds = Double(args.removeFirst())
    case "--tag": tagOverride = args.removeFirst()
    case "--seek-test":
        let p = args.removeFirst().split(separator: ":").compactMap { Double($0) }
        if p.count == 2 { seekTest = (p[0], p[1]) }
    case "--no-passthrough": allowPassthrough = false
    case "--audio": pickAudio = Int(args.removeFirst())
    case "--sub": pickSub = Int(args.removeFirst())
    default: argPath = a
    }
}
let path: String = argPath ?? {
    print("用法: PlayerProto <文件> [--seconds N] [--tag hvc1|dvh1] [--seek-test 何时:目标]")
    exit(2)
}()

func fmtTime(_ t: Double) -> String {
    let s = max(0, Int(t.isFinite ? t : 0))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - 播放引擎

final class Engine {
    let demuxer: Demuxer
    let videoRenderer: AVSampleBufferVideoRenderer
    let audioRenderer: AVSampleBufferAudioRenderer?
    let synchronizer = AVSampleBufferRenderSynchronizer()
    let queue = DispatchQueue(label: "feed")

    // 以下只在 queue 上访问
    private var pendingVideo: [CMSampleBuffer] = []
    private var pendingAudio: [CMSampleBuffer] = []
    private var eof = false
    private var generation = 0          // 每次跳转加 1, 作废旧的回调
    private var waitingToStart = true   // 开始/跳转后, 等音频缓冲够了再启动时钟
    private var startTime: CMTime = .zero
    private var audioBufferedUntil: CMTime = .invalid
    private var wantPlaying = true
    private(set) var videoEnqueued = 0
    private(set) var audioEnqueued = 0

    private(set) var playing = true     // 主线程
    var duration: Double { demuxer.info.duration }
    /// 字幕回调 (主线程)
    var onSubtitle: ((SubEvent) -> Void)?
    var onSubtitleReset: (() -> Void)?
    var currentTime: Double { synchronizer.currentTime().seconds }
    var isEOF: Bool { queue.sync { eof && pendingVideo.isEmpty } }

    init(demuxer: Demuxer, videoRenderer: AVSampleBufferVideoRenderer) {
        self.demuxer = demuxer
        self.videoRenderer = videoRenderer
        audioRenderer = demuxer.audioTracks.isEmpty ? nil : AVSampleBufferAudioRenderer()
        synchronizer.addRenderer(videoRenderer)
        if let a = audioRenderer { synchronizer.addRenderer(a) }
    }

    func start() {
        queue.async { self.beginFeeding() }
        // 安全网: 渲染器"就绪但暂时没给数据"时不一定会再回调, 定时补一次
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.pump() }
        }
    }

    private func beginFeeding() {
        let gen = generation
        videoRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.pump()
        }
        audioRenderer?.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.pump()
        }
    }

    /// 读包并分发给两个渲染器: 哪边缺数据就继续读; 任一边积压超过上限就先停, 防止内存上涨。
    private func pump() {
        while true {
            while !pendingVideo.isEmpty && videoRenderer.isReadyForMoreMediaData {
                videoRenderer.enqueue(pendingVideo.removeFirst())
                videoEnqueued += 1
            }
            if let a = audioRenderer {
                while !pendingAudio.isEmpty && a.isReadyForMoreMediaData {
                    let sb = pendingAudio.removeFirst()
                    a.enqueue(sb)
                    audioEnqueued += 1
                    audioBufferedUntil = CMSampleBufferGetPresentationTimeStamp(sb) + CMSampleBufferGetDuration(sb)
                }
            }
            maybeStartClock()

            let videoHungry = videoRenderer.isReadyForMoreMediaData && pendingVideo.isEmpty
            let audioHungry = (audioRenderer?.isReadyForMoreMediaData ?? false) && pendingAudio.isEmpty
            let backlogOK = pendingVideo.count < 240 && pendingAudio.count < 400
            guard !eof, videoHungry || audioHungry, backlogOK else { return }

            switch demuxer.readPacket() {
            case .video(let sb): pendingVideo.append(sb)
            case .audio(let bufs): if audioRenderer != nil { pendingAudio.append(contentsOf: bufs) }
            case .subtitle(let ev): DispatchQueue.main.async { self.onSubtitle?(ev) }
            case nil:
                eof = true
                maybeStartClock()
                return
            }
        }
    }

    private func maybeStartClock() {
        guard waitingToStart else { return }
        var ready = videoEnqueued > 0
        if audioRenderer != nil && demuxer.audio != nil {
            ready = ready && audioBufferedUntil.isValid && (audioBufferedUntil - startTime).seconds >= 0.3
        }
        guard ready || eof else { return }
        waitingToStart = false
        synchronizer.setRate(wantPlaying ? 1 : 0, time: startTime)
    }

    func togglePause() {
        playing.toggle()
        let p = playing
        queue.async {
            self.wantPlaying = p
            if !self.waitingToStart { self.synchronizer.rate = p ? 1 : 0 }
        }
    }

    /// 切换音轨/字幕轨: 在读包线程上换解码器, 然后原地跳转一次重新填充缓冲
    func selectAudio(_ index: Int32) {
        queue.async { self.demuxer.selectAudio(index) }
        seek(to: currentTime)
    }
    func selectSubtitle(_ index: Int32) {
        queue.async { self.demuxer.selectSubtitle(index) }
        seek(to: currentTime)
    }

    func seek(to target: Double) {
        let t = min(max(0, target), max(0, duration - 0.5))
        DispatchQueue.main.async { self.onSubtitleReset?() }
        queue.async {
            self.synchronizer.rate = 0
            self.generation += 1
            self.videoRenderer.stopRequestingMediaData()
            self.audioRenderer?.stopRequestingMediaData()
            self.videoRenderer.flush()
            self.audioRenderer?.flush()
            self.pendingVideo.removeAll()
            self.pendingAudio.removeAll()
            self.eof = false
            self.audioBufferedUntil = .invalid
            self.demuxer.seek(to: t)
            self.startTime = CMTime(seconds: t, preferredTimescale: 90000)
            self.waitingToStart = true
            self.beginFeeding()
            self.pump()
        }
    }
}

// MARK: - 界面

final class PlayerView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()
    let subLayer = CALayer()            // 字幕: 普通 SDR 图层, 叠在 HDR 视频之上
    var videoSize = CGSize(width: 16, height: 9)
    let overlay = NSTextField(labelWithString: "")
    let bar = NSView()
    let playButton = NSButton(title: "⏸", target: nil, action: nil)
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    var onKey: ((NSEvent) -> Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resizeAspect
        videoLayer.frame = bounds
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(videoLayer)
        layer?.addSublayer(subLayer)

        overlay.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        overlay.textColor = .white
        overlay.drawsBackground = true
        overlay.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        overlay.maximumNumberOfLines = 0
        overlay.frame = NSRect(x: 10, y: frame.height - 136, width: 640, height: 126)
        overlay.autoresizingMask = [.minYMargin]
        addSubview(overlay)

        bar.frame = NSRect(x: 0, y: 0, width: frame.width, height: 36)
        bar.autoresizingMask = [.width]
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        addSubview(bar)

        playButton.isBordered = false
        playButton.font = .systemFont(ofSize: 16)
        playButton.contentTintColor = .white
        playButton.frame = NSRect(x: 8, y: 4, width: 28, height: 28)
        bar.addSubview(playButton)

        slider.isContinuous = false   // 松开鼠标才跳转
        slider.frame = NSRect(x: 44, y: 8, width: frame.width - 44 - 130, height: 20)
        slider.autoresizingMask = [.width]
        bar.addSubview(slider)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.textColor = .white
        timeLabel.alignment = .right
        timeLabel.frame = NSRect(x: frame.width - 124, y: 10, width: 116, height: 16)
        timeLabel.autoresizingMask = [.minXMargin]
        bar.addSubview(timeLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 视频在窗口里实际占的区域 (保持比例)
    var videoRect: CGRect { AVMakeRect(aspectRatio: videoSize, insideRect: bounds) }

    func showSubtitles(_ events: [SubEvent]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        let vr = videoRect
        subLayer.frame = bounds
        let scale = window?.backingScaleFactor ?? 2
        for ev in events {
            // 图形字幕: 画布坐标 (左上原点) -> 视频区域 (左下原点)
            for (img, r) in ev.images {
                let sx = vr.width / ev.canvas.width, sy = vr.height / ev.canvas.height
                let l = CALayer()
                l.contents = img
                l.frame = CGRect(x: vr.minX + r.minX * sx, y: vr.maxY - r.maxY * sy, width: r.width * sx, height: r.height * sy)
                subLayer.addSublayer(l)
            }
            // 文本字幕: 底部居中, 白字黑边, 字号随视频高度缩放
            if let text = ev.text {
                let size = max(14, vr.height * 0.045)
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                let attr = NSAttributedString(string: text, attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: style,
                ])
                let maxW = vr.width * 0.9
                let br = attr.boundingRect(with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
                let t = CATextLayer()
                t.string = attr
                t.isWrapped = true
                t.alignmentMode = .center
                t.contentsScale = scale
                t.shadowColor = NSColor.black.cgColor   // 阴影当描边, 不会把白字吃细
                t.shadowOpacity = 1
                t.shadowRadius = max(1.5, size * 0.06)
                t.shadowOffset = .zero
                let h = ceil(br.height) + 4
                t.frame = CGRect(x: vr.midX - maxW / 2, y: vr.minY + vr.height * 0.06, width: maxW, height: h)
                subLayer.addSublayer(t)
            }
        }
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        if onKey?(e) != true { super.keyDown(with: e) }
    }
}

final class App: NSObject, NSApplicationDelegate {
    let demuxer: Demuxer
    let engine: Engine
    let window: NSWindow
    let view: PlayerView
    var subEvents: [SubEvent] = []
    var shownSubs = ""

    init(demuxer: Demuxer) {
        self.demuxer = demuxer
        let i = demuxer.info
        let w: CGFloat = 1280
        let h = w * CGFloat(i.height) / CGFloat(max(i.width, 1))
        view = PlayerView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        engine = Engine(demuxer: demuxer, videoRenderer: view.videoLayer.sampleBufferRenderer)
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = (path as NSString).lastPathComponent
        window.contentView = view
        window.center()
        view.playButton.target = self
        view.playButton.action = #selector(togglePause)
        view.slider.target = self
        view.slider.action = #selector(sliderMoved)
        view.onKey = { [weak self] e in self?.handleKey(e) ?? false }
        view.videoSize = CGSize(width: i.width, height: i.height)
        engine.onSubtitle = { [weak self] ev in self?.addSubtitle(ev) }
        engine.onSubtitleReset = { [weak self] in self?.subEvents.removeAll(); self?.refreshSubtitles(force: true) }
    }

    func addSubtitle(_ ev: SubEvent) {
        // 跳转时补读的字幕可能和正常读到的重复
        if subEvents.contains(where: { $0.start == ev.start && $0.text == ev.text && $0.images.count == ev.images.count }) { return }
        // "直到下一条" 的旧事件在新事件开始时结束
        for k in subEvents.indices where subEvents[k].end == .infinity && subEvents[k].start <= ev.start {
            subEvents[k].end = ev.start
        }
        subEvents.append(ev)
    }

    func refreshSubtitles(force: Bool = false) {
        let t = engine.currentTime
        subEvents.removeAll { $0.end < t - 1 }
        let active = subEvents.filter { $0.start <= t && t < $0.end && ($0.text != nil || !$0.images.isEmpty) }
        let key = active.map { "\($0.start)|\($0.text ?? "")|\($0.images.count)" }.joined(separator: ";") + "\(view.bounds.size)"
        if force || key != shownSubs {
            shownSubs = key
            view.showSubtitles(active)
        }
    }

    func cycleAudio() {
        let tracks = demuxer.audioTracks
        guard !tracks.isEmpty else { return }
        let cur = tracks.firstIndex { $0.index == demuxer.audio?.index } ?? -1
        let next = tracks[(cur + 1) % tracks.count]
        print("切换音轨 -> \(next.label)")
        engine.selectAudio(next.index)
    }

    func cycleSubtitle() {
        let tracks = demuxer.subtitleTracks
        guard !tracks.isEmpty else { return }
        let cur = tracks.firstIndex { $0.index == demuxer.subtitle?.index } ?? -1
        // 顺序: 轨道 1 -> 2 -> ... -> 关闭 -> 轨道 1
        let nextIdx = cur + 1
        let index: Int32 = nextIdx < tracks.count ? tracks[nextIdx].index : -1
        print("切换字幕 -> \(index >= 0 ? tracks[nextIdx].label : "关闭")")
        engine.selectSubtitle(index)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        engine.start()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.refreshSubtitles() }

        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        if let seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
        if let s = seekTest {
            DispatchQueue.main.asyncAfter(deadline: .now() + s.at) { [weak self] in
                print("seek-test: 跳到 \(s.to)s")
                self?.engine.seek(to: s.to)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc func togglePause() {
        engine.togglePause()
        view.playButton.title = engine.playing ? "⏸" : "▶"
    }

    @objc func sliderMoved() {
        engine.seek(to: view.slider.doubleValue * engine.duration)
    }

    func handleKey(_ e: NSEvent) -> Bool {
        switch e.keyCode {
        case 49: togglePause()                                   // 空格
        case 123: engine.seek(to: engine.currentTime - 10)       // ←
        case 124: engine.seek(to: engine.currentTime + 10)       // →
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "a": cycleAudio()
            case "s": cycleSubtitle()
            default: return false
            }
        }
        return true
    }

    func tick() {
        let i = demuxer.info
        let screen = window.screen ?? NSScreen.main
        let edrNow = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        let edrMax = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        let vr = engine.videoRenderer
        let status: String
        switch vr.status {
        case .rendering: status = "rendering"
        case .failed: status = "FAILED: \(vr.error?.localizedDescription ?? "?")"
        default: status = "unknown"
        }
        var aStatus = demuxer.audioTracks.isEmpty ? "无音轨" : "关闭"
        if let ar = engine.audioRenderer, let a = demuxer.audio {
            let n = (demuxer.audioTracks.firstIndex { $0.index == a.index } ?? 0) + 1
            aStatus = "[\(n)/\(demuxer.audioTracks.count)] " + a.label
                + (ar.status == .failed ? "  FAILED: \(ar.error?.localizedDescription ?? "?")" : "")
        }
        var sStatus = demuxer.subtitleTracks.isEmpty ? "无字幕轨" : "关闭"
        if let sd = demuxer.subtitle, let k = demuxer.subtitleTracks.firstIndex(where: { $0.index == sd.index }) {
            sStatus = "[\(k + 1)/\(demuxer.subtitleTracks.count)] " + demuxer.subtitleTracks[k].label
                + (sd.isBitmap ? " (图形)" : " (文本)")
        }
        let t = engine.currentTime
        var hdr = i.transfer
        if i.hasMDCV { hdr += " +MDCV" }
        if i.hasCLL { hdr += " +CLL" }
        view.overlay.stringValue = """
        \(i.codec.uppercased()) \(i.width)x\(i.height) \(String(format: "%.3g", i.fps))fps   标签: \(i.tag)
        杜比视界: \(i.dovi?.label ?? "无")\(i.doviNote.isEmpty ? "" : " (\(i.doviNote), RPU 已转 \(demuxer.rpuConverted) 失败 \(demuxer.rpuFailed))")   HDR: \(hdr)
        渲染: AVSampleBufferDisplayLayer (系统硬件解码)  状态: \(status)
        音频: \(aStatus)
        字幕: \(sStatus)
        屏幕 EDR 余量: 当前 \(String(format: "%.2f", edrNow))x / 最大 \(String(format: "%.2f", edrMax))x
        已送入: 视频 \(engine.videoEnqueued) 帧 / 音频 \(engine.audioEnqueued) 块
        """
        if engine.duration > 0 {
            view.slider.doubleValue = t / engine.duration
            view.timeLabel.stringValue = "\(fmtTime(t)) / \(fmtTime(engine.duration))"
        }
        print("t=\(String(format: "%.2f", t)) rpu=\(demuxer.rpuConverted)/\(demuxer.rpuFailed) v=\(engine.videoEnqueued) a=\(engine.audioEnqueued) status=\(status) audio=\(engine.audioRenderer.map { $0.status == .failed ? "FAILED" : "ok" } ?? "-") edr=\(String(format: "%.2f", edrNow))")
        if seconds == nil && engine.isEOF && t >= engine.duration - 0.1 && engine.playing {
            togglePause()
        }
    }
}

let demuxer: Demuxer
do {
    demuxer = try Demuxer(path: path, tagOverride: tagOverride)
} catch {
    print("错误: \(error)")
    exit(1)
}
if let n = pickAudio {
    demuxer.selectAudio(n > 0 && n <= demuxer.audioTracks.count ? demuxer.audioTracks[n - 1].index : -1)
}
if let n = pickSub {
    demuxer.selectSubtitle(n > 0 && n <= demuxer.subtitleTracks.count ? demuxer.subtitleTracks[n - 1].index : -1)
}
let i = demuxer.info
print("文件: \(path)")
if !i.doviNote.isEmpty { print("杜比视界: \(i.doviNote)") }
print("视频: \(i.codec) \(i.width)x\(i.height) \(i.fps)fps 标签=\(i.tag) DV=\(i.dovi?.label ?? "无") 传递函数=\(i.transfer) MDCV=\(i.hasMDCV) CLL=\(i.hasCLL)")
print("音频: \(demuxer.audio?.label ?? "无")")
for (k, t) in demuxer.audioTracks.enumerated() { print("  音轨 \(k + 1): \(t.label)") }
for (k, t) in demuxer.subtitleTracks.enumerated() { print("  字幕 \(k + 1): \(t.label)") }

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = App(demuxer: demuxer)
app.delegate = delegate
app.run()
