// 播放窗口的内容视图: 视频图层 + 字幕图层 + 信息面板 + 提示 + 悬浮控制条。
// 控制条/信息面板/空字幕图层在不需要时真正隐藏 (isHidden), 让系统在全屏时可以把视频直接送到屏幕, 更省电。

import AppKit
import AVFoundation
import CoreText

protocol PlayerViewDelegate: AnyObject {
    func playerViewTogglePause()
    func playerViewSeek(toFraction f: Double)
    func playerViewToggleFullScreen()
    func playerViewOpen(_ url: URL)
    func playerViewAudioMenu() -> NSMenu
    func playerViewSubtitleMenu() -> NSMenu
    func playerViewKeyDown(_ e: NSEvent) -> Bool
    var playerViewIsPlaying: Bool { get }
    func playerViewSkip(_ seconds: Double)
    func playerViewSetVolume(_ v: Float)
    func playerViewTogglePiP()
    func playerViewAdjustVolume(by d: Float)
    func playerViewMagnify(by factor: CGFloat)
}

/// 画面比例: 自动 (按文件), 强制比例, 裁切填满窗口
enum AspectMode: Int, CaseIterable {
    case auto, r16x9, r4x3, r185, r235, fill
    var title: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .r16x9: return "16:9"
        case .r4x3: return "4:3"
        case .r185: return "1.85:1"
        case .r235: return "2.35:1"
        case .fill: return String(localized: "裁切填满窗口")
        }
    }
    var ratio: Double? {
        switch self {
        case .r16x9: return 16.0 / 9
        case .r4x3: return 4.0 / 3
        case .r185: return 1.85
        case .r235: return 2.35
        default: return nil
        }
    }
}

final class PlayerView: NSView {
    weak var delegate: PlayerViewDelegate?

    private(set) var videoLayer = AVSampleBufferDisplayLayer()
    private let subLayer = CALayer()
    /// 纯音频文件: 专辑封面 (没有封面时显示音符图标) 和标题
    private let artLayer = CALayer()
    private let artTitle = NSTextField(labelWithString: "")
    /// 画面的像素尺寸 (ASS 字幕按它排版)
    var videoSize = CGSize(width: 16, height: 9)
    /// 显示尺寸: 已按像素宽高比和旋转修正; nil = 同 videoSize
    var displaySize: CGSize? { didSet { needsLayout = true } }
    /// 显示时逆时针旋转角度 (0 / ±90 / 180)
    var rotation = 0 { didSet { needsLayout = true } }
    var aspectMode: AspectMode = .auto {
        didSet { needsLayout = true; layoutSubtreeIfNeeded(); showSubtitles(lastSubs) }
    }

    let infoLabel = NSTextField(labelWithString: "")
    private let toastLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: String(localized: "将视频文件拖到这里，或按 ⌘O 打开\n按 ⇧⌘O 打开网络地址"))
    private let busyBox = NSVisualEffectView()   // 转圈 + 文字, 深色圆角底, 亮画面上也看得清
    private let spinner = NSProgressIndicator()
    private let busyLabel = NSTextField(labelWithString: "")
    private var busySpinning = true

    // 控制条: 上排进度 (时间 | 进度条 | 总长/剩余), 下排按钮 (音量 | 后退 播放 前进 | 音轨 字幕 画中画 全屏)
    private let bar = NSVisualEffectView()
    private let playButton = NSButton()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let scrub = ScrubBar()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let audioButton = NSButton()
    private let subButton = NSButton()
    private let pipButton = NSButton()
    private let fullButton = NSButton()
    private let volumeButton = NSButton()
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    /// 悬停在进度条上时的时间气泡
    private let hoverBubble = NSTextField(labelWithString: "")
    /// Picture at the hovered time, above the bubble (hidden until one arrives)
    private let hoverPreview = NSView()
    /// Supplies preview pictures (time in seconds, answer on the main thread); nil = no previews for this source
    var previewSource: ((Double, @escaping (CGImage?) -> Void) -> Void)? { didSet { if previewSource == nil { hoverPreview.isHidden = true } } }
    /// 顶部渐暗 + 标题 (标题栏隐藏了标题, 控制条出现时在这里显示)
    private let topShade = CAGradientLayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let emptyIcon = NSImageView()
    private let recentList = RecentList()
    private var duration: Double = 0
    private var currentTime: Double = 0
    private var showRemaining = UserDefaults.standard.bool(forKey: "playerShowRemaining")
    private var volumeBeforeMute: Float = 1
    /// 章节 (起点秒, 标题), 进度条分隔和悬停提示用
    var chapterMarks: [(start: Double, title: String)] = [] { didSet { updateChapterTicks() } }
    var title: String = "" { didSet { titleLabel.stringValue = title } }

    private var hideTimer: Timer?
    private var controlsVisible = true
    private var tracking: NSTrackingArea?
    private var toastTimer: Timer?
    private var lastSubs: [SubEvent] = []

    var hasMedia = false {
        didSet {
            emptyLabel.isHidden = hasMedia; emptyIcon.isHidden = hasMedia
            if hasMedia { showControls() } else { setControlsVisible(true, animated: false); recentList.reload() }
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true   // 裁切填满时超出窗口的画面
        layer?.addSublayer(videoLayer)
        artLayer.contentsGravity = .resizeAspect
        artLayer.isHidden = true
        layer?.addSublayer(artLayer)
        artTitle.font = .systemFont(ofSize: 15, weight: .medium)
        artTitle.textColor = NSColor.white.withAlphaComponent(0.75)
        artTitle.alignment = .center
        artTitle.lineBreakMode = .byTruncatingMiddle
        artTitle.isHidden = true
        addSubview(artTitle)
        subLayer.isHidden = true
        layer?.addSublayer(subLayer)
        configureVideoLayer(videoLayer)

        emptyIcon.image = NSApp.applicationIconImage
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        emptyIcon.alphaValue = 0.9
        addSubview(emptyIcon)
        emptyLabel.font = .systemFont(ofSize: 15, weight: .regular)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 0
        addSubview(emptyLabel)
        recentList.onOpen = { [weak self] u in self?.delegate?.playerViewOpen(u) }
        recentList.reload()
        addSubview(recentList)

        busyBox.material = .hudWindow
        busyBox.blendingMode = .withinWindow
        busyBox.state = .active
        busyBox.appearance = NSAppearance(named: .darkAqua)
        busyBox.wantsLayer = true
        busyBox.layer?.cornerRadius = 10
        busyBox.layer?.masksToBounds = true
        busyBox.isHidden = true
        addSubview(busyBox)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        busyBox.addSubview(spinner)
        busyLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        busyLabel.textColor = .white
        busyBox.addSubview(busyLabel)

        infoLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .white
        infoLabel.drawsBackground = true
        infoLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        infoLabel.maximumNumberOfLines = 0
        infoLabel.isHidden = true
        addSubview(infoLabel)

        toastLabel.font = .systemFont(ofSize: 14, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.drawsBackground = true
        toastLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        toastLabel.wantsLayer = true
        toastLabel.layer?.cornerRadius = 8
        toastLabel.layer?.masksToBounds = true
        toastLabel.isHidden = true
        addSubview(toastLabel)

        topShade.colors = [NSColor.black.withAlphaComponent(0.6).cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        topShade.startPoint = CGPoint(x: 0.5, y: 1)
        topShade.endPoint = CGPoint(x: 0.5, y: 0)
        topShade.opacity = 0
        layer?.addSublayer(topShade)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.isHidden = true
        addSubview(titleLabel)

        setupBar()
        registerForDraggedTypes([.fileURL, .URL, .string])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configureVideoLayer(_ l: AVSampleBufferDisplayLayer) {
        // 画面位置和比例由 pictureRect 决定 (像素宽高比、强制比例、裁切填满), 图层只负责拉伸
        l.videoGravity = .resize
        // Defaults to false on macOS (AVPlayer asserts this itself); without it the display dims and sleeps during playback
        l.preventsDisplaySleepDuringVideoPlayback = true
        placeVideoLayer(l)
        l.backgroundColor = NSColor.black.cgColor
    }

    /// 每打开一个文件换一个新的视频图层 (渲染器只能属于一个同步器)
    func resetVideoLayer() -> AVSampleBufferDisplayLayer {
        let l = AVSampleBufferDisplayLayer()
        configureVideoLayer(l)
        layer?.replaceSublayer(videoLayer, with: l)
        videoLayer = l
        showSubtitles([])
        return l
    }

    // MARK: 控制条

    private func setupBar() {
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 14
        bar.layer?.masksToBounds = true
        addSubview(bar)

        symbolButton(playButton, "pause.fill", String(localized: "播放/暂停 (空格)"), #selector(playClicked))
        symbolButton(backButton, "gobackward.10", String(localized: "后退 10 秒 (←)"), #selector(backClicked))
        symbolButton(forwardButton, "goforward.10", String(localized: "前进 10 秒 (→)"), #selector(forwardClicked))
        symbolButton(audioButton, "speaker.wave.2.bubble", String(localized: "音轨 (A)"), #selector(audioClicked))
        symbolButton(subButton, "captions.bubble", String(localized: "字幕 (S)"), #selector(subClicked))
        symbolButton(pipButton, "pip.enter", String(localized: "画中画 (⌥⌘P)"), #selector(pipClicked))
        symbolButton(fullButton, "arrow.up.left.and.arrow.down.right", String(localized: "全屏 (⌃⌘F)"), #selector(fullClicked))
        symbolButton(volumeButton, "speaker.wave.2.fill", String(localized: "静音"), #selector(muteClicked))

        for l in [timeLabel, durationLabel] {
            l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            l.textColor = NSColor.white.withAlphaComponent(0.85)
            bar.addSubview(l)
        }
        timeLabel.alignment = .left
        durationLabel.alignment = .right
        // 点总长切换成剩余时间
        durationLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(durationClicked)))
        durationLabel.toolTip = String(localized: "点按切换总时长 / 剩余时间")

        scrub.onSeek = { [weak self] f in self?.delegate?.playerViewSeek(toFraction: f) }
        scrub.onHover = { [weak self] h in self?.showHover(h) }
        bar.addSubview(scrub)

        volumeSlider.controlSize = .mini
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeMoved)
        volumeSlider.toolTip = String(localized: "音量 (↑ ↓)")
        bar.addSubview(volumeSlider)

        hoverBubble.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        hoverBubble.textColor = .white
        hoverBubble.alignment = .center
        hoverBubble.drawsBackground = true
        hoverBubble.backgroundColor = NSColor.black.withAlphaComponent(0.75)
        hoverBubble.wantsLayer = true
        hoverBubble.layer?.cornerRadius = 5
        hoverBubble.layer?.masksToBounds = true
        hoverBubble.isHidden = true
        addSubview(hoverBubble)
        hoverPreview.wantsLayer = true
        hoverPreview.layer?.backgroundColor = NSColor.black.cgColor
        hoverPreview.layer?.cornerRadius = 6
        hoverPreview.layer?.masksToBounds = true
        hoverPreview.layer?.borderWidth = 1
        hoverPreview.layer?.borderColor = NSColor.white.withAlphaComponent(0.3).cgColor
        hoverPreview.layer?.contentsGravity = .resizeAspectFill
        hoverPreview.isHidden = true
        addSubview(hoverPreview)
        updateSkipButtons()
        NotificationCenter.default.addObserver(self, selector: #selector(updateSkipButtons),
                                               name: UserDefaults.didChangeNotification, object: nil)
    }

    /// 跳转秒数可以在设置里改: 按钮图标和提示跟着变
    @objc private func updateSkipButtons() {
        let n = Int(Prefs.skipSeconds)
        guard backButton.tag != n else { return }
        backButton.tag = n
        backButton.image = NSImage(systemSymbolName: "gobackward.\(n)", accessibilityDescription: nil)
        forwardButton.image = NSImage(systemSymbolName: "goforward.\(n)", accessibilityDescription: nil)
        backButton.toolTip = String(localized: "后退 \(n) 秒 (←)")
        forwardButton.toolTip = String(localized: "前进 \(n) 秒 (→)")
    }

    private func symbolButton(_ b: NSButton, _ name: String, _ tip: String, _ action: Selector) {
        b.image = NSImage(systemSymbolName: name, accessibilityDescription: tip)
        b.isBordered = false
        b.bezelStyle = .regularSquare
        b.imageScaling = .scaleProportionallyUpOrDown
        b.contentTintColor = .white
        b.toolTip = tip
        b.target = self
        b.action = action
        bar.addSubview(b)
    }

    /// 播放画中画是否可用 (纯音频时不可用)
    var pipAvailable = true { didSet { pipButton.isEnabled = pipAvailable; pipButton.alphaValue = pipAvailable ? 1 : 0.35 } }

    /// v above 1 (amplified): the slider stays at its end and the icon takes the accent colour
    func setVolume(_ v: Float) {
        volumeSlider.floatValue = min(1, v)
        volumeButton.contentTintColor = v > 1 ? Palette.apricot : .white
        let name = v <= 0 ? "speaker.slash.fill" : v < 0.34 ? "speaker.wave.1.fill" : v < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        if volumeButton.image?.accessibilityDescription != name {
            volumeButton.image = NSImage(systemSymbolName: name, accessibilityDescription: name)
        }
    }

    private func updateChapterTicks() {
        scrub.chapters = duration > 0 ? chapterMarks.map { $0.start / duration } : []
    }

    private func showHover(_ h: (Double, CGFloat)?) {
        guard let (f, x) = h, duration > 0 else { hoverBubble.isHidden = true; hoverPreview.isHidden = true; return }
        let t = f * duration
        var text = formatTime(t)
        if let c = chapterMarks.last(where: { $0.start <= t + 0.01 }) { text += "  " + c.title }
        hoverBubble.stringValue = text
        hoverBubble.sizeToFit()
        let w = hoverBubble.frame.width + 14, h: CGFloat = 20
        let p = convert(CGPoint(x: x, y: scrub.bounds.maxY), from: scrub)
        hoverBubble.frame = CGRect(x: max(8, min(bounds.width - w - 8, p.x - w / 2)).rounded(), y: bar.frame.maxY + 6, width: w, height: h)
        hoverBubble.isHidden = false
        guard let previewSource else { return }
        // Preview picture above the bubble, in the video's shape: at most 240 pt wide and 150 pt tall
        let shape = displaySize ?? videoSize
        let a = shape.width > 0 && shape.height > 0 ? shape.width / shape.height : 16.0 / 9
        let pw = min(240, 150 * a, bounds.width - 16), ph = pw / a
        hoverPreview.frame = CGRect(x: max(8, min(bounds.width - pw - 8, p.x - pw / 2)).rounded(), y: hoverBubble.frame.maxY + 4,
                                    width: pw.rounded(), height: ph.rounded())
        previewSource(t) { [weak self] img in
            guard let self, let img, !self.hoverBubble.isHidden else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.hoverPreview.layer?.contents = img
            CATransaction.commit()
            self.hoverPreview.isHidden = false
        }
    }

    /// 纯音频时显示封面 (data 为 nil 用音符图标) 和标题; show = false 隐藏 (播放视频时)
    func setArtwork(_ data: Data?, title: String, show: Bool) {
        artLayer.isHidden = !show
        artTitle.isHidden = !show
        guard show else { artLayer.contents = nil; return }
        var img: CGImage?
        if let data, let ns = NSImage(data: data) { img = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        if img == nil, let sym = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 160, weight: .light).applying(.init(paletteColors: [.init(white: 0.45, alpha: 1)]))) {
            img = sym.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        artLayer.contents = img
        artTitle.stringValue = title
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeVideoLayer(videoLayer)
        subLayer.frame = bounds
        let side = min(bounds.width, bounds.height) * 0.55
        artLayer.frame = CGRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2 + 20).rounded(),
                                width: side.rounded(), height: side.rounded())
        CATransaction.commit()
        artTitle.frame = CGRect(x: 20, y: artLayer.frame.minY - 34, width: max(0, bounds.width - 40), height: 22)

        // 启动页: 图标、提示文字, 下面是最近播放 (窗口太矮放不下就不显示)
        emptyLabel.sizeToFit()
        var listH = recentList.fittingHeight
        let iconSide: CGFloat = min(112, bounds.height * (listH > 0 ? 0.16 : 0.25))
        if iconSide + 16 + emptyLabel.frame.height + 24 + listH > bounds.height - 140 { listH = 0 }
        let listGap: CGFloat = listH > 0 ? 24 : 0
        let blockH = iconSide + 16 + emptyLabel.frame.height + listGap + listH
        let blockY = (bounds.height - blockH) / 2
        let listW = min(460, bounds.width - 80)
        recentList.frame = CGRect(x: ((bounds.width - listW) / 2).rounded(), y: blockY.rounded(), width: listW, height: listH)
        recentList.isHidden = emptyLabel.isHidden || listH == 0
        let labelY = blockY + listH + listGap
        emptyLabel.frame.origin = CGPoint(x: ((bounds.width - emptyLabel.frame.width) / 2).rounded(), y: labelY.rounded())
        emptyIcon.frame = CGRect(x: ((bounds.width - iconSide) / 2).rounded(), y: (labelY + emptyLabel.frame.height + 16).rounded(),
                                 width: iconSide, height: iconSide)
        emptyIcon.isHidden = emptyLabel.isHidden
        busyLabel.sizeToFit()
        let lw = min(busyLabel.frame.width, bounds.width - 100), bh: CGFloat = 36
        let lx: CGFloat = busySpinning ? 40 : 16   // 不转圈时文字左移
        let bw = lx + lw + 16
        busyBox.frame = CGRect(x: ((bounds.width - bw) / 2).rounded(), y: ((bounds.height - bh) / 2).rounded(), width: bw, height: bh)
        spinner.frame = CGRect(x: 14, y: (bh - 16) / 2, width: 16, height: 16)
        busyLabel.frame = CGRect(x: lx, y: ((bh - busyLabel.frame.height) / 2).rounded(), width: lw, height: busyLabel.frame.height)

        // 控制条: 两排, 宽度随窗口, 最宽 820
        let w = min(bounds.width - 32, 820), h: CGFloat = 76
        bar.frame = CGRect(x: ((bounds.width - w) / 2).rounded(), y: 16, width: w, height: h)
        let pad: CGFloat = 16, tw: CGFloat = 64
        // 上排: 时间 | 进度条 | 总长
        let topY: CGFloat = h - 30
        timeLabel.frame = CGRect(x: pad, y: topY + 3, width: tw, height: 14)
        durationLabel.frame = CGRect(x: w - pad - tw, y: topY + 3, width: tw, height: 14)
        scrub.frame = CGRect(x: timeLabel.frame.maxX + 4, y: topY, width: durationLabel.frame.minX - timeLabel.frame.maxX - 8, height: 20)
        // 下排
        let rowY: CGFloat = 10, s: CGFloat = 18
        volumeButton.frame = CGRect(x: pad, y: rowY + 4, width: s, height: s)
        volumeSlider.frame = CGRect(x: volumeButton.frame.maxX + 8, y: rowY + 5, width: min(90, w * 0.14), height: 16)
        let big: CGFloat = 26, gap: CGFloat = 26
        playButton.frame = CGRect(x: ((w - big) / 2).rounded(), y: rowY, width: big, height: big)
        backButton.frame = CGRect(x: playButton.frame.minX - gap - 20, y: rowY + 3, width: 20, height: 20)
        forwardButton.frame = CGRect(x: playButton.frame.maxX + gap, y: rowY + 3, width: 20, height: 20)
        var x = w - pad - s
        for b in [fullButton, pipButton, subButton, audioButton] {
            b.frame = CGRect(x: x, y: rowY + 4, width: s, height: s)
            x -= s + 18
        }

        topShade.frame = CGRect(x: 0, y: bounds.height - 80, width: bounds.width, height: 80)
        titleLabel.frame = CGRect(x: 90, y: bounds.height - 26, width: max(0, bounds.width - 180), height: 17)

        infoLabel.sizeToFit()
        infoLabel.frame.origin = CGPoint(x: 16, y: bounds.height - infoLabel.frame.height - 40)
        toastLabel.sizeToFit()
        toastLabel.frame.size.width += 24
        toastLabel.frame.size.height += 8
        toastLabel.frame.origin = CGPoint(x: (bounds.width - toastLabel.frame.width) / 2, y: bounds.height - 90)
    }

    func updateTime(current: Double, duration: Double, playing: Bool, bufferedUntil: Double? = nil) {
        let durChanged = duration != self.duration
        self.duration = duration
        currentTime = current
        if durChanged { updateChapterTicks() }
        timeLabel.stringValue = formatTime(current)
        durationLabel.stringValue = duration <= 0 ? String(localized: "直播")
            : showRemaining ? "-" + formatTime(max(0, duration - current)) : formatTime(duration)
        scrub.isEnabled = duration > 0
        if duration > 0 {
            scrub.played = current / duration
            scrub.buffered = bufferedUntil.map { min(1, $0 / duration) } ?? 0
        }
        let name = playing ? "pause.fill" : "play.fill"
        if playButton.image?.accessibilityDescription != name {
            playButton.image = NSImage(systemSymbolName: name, accessibilityDescription: name)
        }
        if !playing { showControls() }
    }

    @objc private func durationClicked() {
        showRemaining.toggle()
        UserDefaults.standard.set(showRemaining, forKey: "playerShowRemaining")
        updateTime(current: currentTime, duration: duration, playing: delegate?.playerViewIsPlaying ?? false)
    }
    @objc private func backClicked() { delegate?.playerViewSkip(-Prefs.skipSeconds) }
    @objc private func forwardClicked() { delegate?.playerViewSkip(Prefs.skipSeconds) }
    @objc private func pipClicked() { delegate?.playerViewTogglePiP() }
    @objc private func volumeMoved() {
        setVolume(volumeSlider.floatValue)
        delegate?.playerViewSetVolume(volumeSlider.floatValue)
    }
    @objc private func muteClicked() {
        let v = volumeSlider.floatValue
        if v > 0 { volumeBeforeMute = v }
        let nv: Float = v > 0 ? 0 : max(0.1, volumeBeforeMute)
        setVolume(nv)
        delegate?.playerViewSetVolume(nv)
    }
    @objc private func playClicked() { delegate?.playerViewTogglePause() }
    @objc private func fullClicked() { delegate?.playerViewToggleFullScreen() }
    @objc private func audioClicked() {
        guard let m = delegate?.playerViewAudioMenu() else { return }
        m.popUp(positioning: nil, at: CGPoint(x: 0, y: audioButton.bounds.height + 6), in: audioButton)
    }
    @objc private func subClicked() {
        guard let m = delegate?.playerViewSubtitleMenu() else { return }
        m.popUp(positioning: nil, at: CGPoint(x: 0, y: subButton.bounds.height + 6), in: subButton)
    }

    // MARK: 自动隐藏

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(tracking!)
    }

    override func mouseMoved(with e: NSEvent) { showControls() }
    override func mouseExited(with e: NSEvent) { scheduleHide(after: 0.6) }

    func showControls() {
        setControlsVisible(true, animated: true)
        scheduleHide(after: 2.5)
    }

    private func scheduleHide(after s: TimeInterval) {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            guard let self, self.hasMedia, self.delegate?.playerViewIsPlaying == true else { return }
            // 鼠标停在控制条上时不隐藏
            if let w = self.window {
                let p = self.convert(w.mouseLocationOutsideOfEventStream, from: nil)
                if self.bar.frame.contains(p) { self.scheduleHide(after: 1.5); return }
            }
            self.setControlsVisible(false, animated: true)
        }
    }

    private func setControlsVisible(_ v: Bool, animated: Bool) {
        guard v != controlsVisible else { return }
        controlsVisible = v
        defer { showSubtitles(lastSubs) }   // 字幕跟着控制条上下移动
        let titlebar = window?.standardWindowButton(.closeButton)?.superview
        if v {
            bar.isHidden = false
            titleLabel.isHidden = !hasMedia
            topShade.opacity = hasMedia ? 1 : 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = animated ? 0.15 : 0
                bar.animator().alphaValue = 1
                titleLabel.animator().alphaValue = 1
                titlebar?.animator().alphaValue = 1
            }
        } else {
            topShade.opacity = 0
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = animated ? 0.3 : 0
                bar.animator().alphaValue = 0
                titleLabel.animator().alphaValue = 0
                titlebar?.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, !self.controlsVisible else { return }
                self.bar.isHidden = true   // 真正隐藏, 不只是透明
                self.titleLabel.isHidden = true
                self.hoverBubble.isHidden = true
                self.hoverPreview.isHidden = true
                self.showSubtitles(self.lastSubs)
                if self.window?.styleMask.contains(.fullScreen) == true { NSCursor.setHiddenUntilMouseMoves(true) }
            })
        }
    }

    // MARK: 提示

    /// 正在打开/缓冲: 屏幕中间显示转圈和说明文字; nil 隐藏。spinning = false 时只显示文字 (例如出错)
    func setBusy(_ text: String?, spinning: Bool = true) {
        if let text {
            if busyLabel.stringValue != text { busyLabel.stringValue = text; needsLayout = true }
            if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            if busySpinning != spinning { busySpinning = spinning; needsLayout = true }
            if busyBox.isHidden {
                busyBox.isHidden = false
                emptyLabel.isHidden = true; emptyIcon.isHidden = true; recentList.isHidden = true
                needsLayout = true
            }
        } else if !busyBox.isHidden {
            busyBox.isHidden = true
            spinner.stopAnimation(nil)
            emptyLabel.isHidden = hasMedia; emptyIcon.isHidden = hasMedia
            needsLayout = true
        }
    }

    func showToast(_ text: String, seconds: TimeInterval = 2.5) {
        toastLabel.stringValue = text
        toastLabel.isHidden = false
        needsLayout = true
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.toastLabel.isHidden = true
        }
    }

    // MARK: 字幕

    /// 画面应显示的宽高比 (已旋转)
    var pictureAspect: CGSize {
        if let r = aspectMode.ratio { return CGSize(width: r, height: 1) }
        let s = displaySize ?? videoSize
        return s.width > 0 && s.height > 0 ? s : CGSize(width: 16, height: 9)
    }

    /// 画面占的区域 (裁切填满时比视图大, 超出部分被裁掉)
    var pictureRect: CGRect {
        let a = pictureAspect
        if aspectMode == .fill {
            let scale = max(bounds.width / a.width, bounds.height / a.height)
            let w = a.width * scale, h = a.height * scale
            return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        }
        return AVMakeRect(aspectRatio: a, insideRect: bounds)
    }

    /// 字幕排版区域: 画面可见的部分
    var videoRect: CGRect { pictureRect.intersection(bounds) }

    private func placeVideoLayer(_ l: CALayer) {
        let r = pictureRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 旋转 90° 时图层本身按未旋转的宽高摆放, 再绕中心转
        let sideways = rotation % 180 != 0
        l.setAffineTransform(.identity)
        l.bounds = CGRect(x: 0, y: 0, width: sideways ? r.height : r.width, height: sideways ? r.width : r.height)
        l.position = CGPoint(x: r.midX, y: r.midY)
        l.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
        CATransaction.commit()
    }

    func showSubtitles(_ events: [SubEvent]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lastSubs = events
        subLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        subLayer.isHidden = events.isEmpty   // 没有字幕时不留空图层
        let barTop: CGFloat? = controlsVisible && !bar.isHidden ? bar.frame.maxY : nil
        Self.layoutSubtitles(events, into: subLayer, bounds: bounds, picture: pictureRect, visible: videoRect,
                             scale: window?.backingScaleFactor ?? 2, barTop: barTop)
        CATransaction.commit()
    }

    /// Subtitles drawn over a picture of the given size (screenshots), laid out as on screen with the picture filling the view
    static func subtitleOverlay(_ events: [SubEvent], size: CGSize) -> CGImage? {
        guard !events.isEmpty, size.width >= 1, size.height >= 1 else { return nil }
        let rect = CGRect(origin: .zero, size: size)
        let root = CALayer()
        root.frame = rect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutSubtitles(events, into: root, bounds: rect, picture: rect, visible: rect, scale: 1, barTop: nil)
        CATransaction.commit()
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        root.render(in: ctx)
        return ctx.makeImage()
    }

    /// Lays out subtitle layers. bounds: the view; picture: where the whole picture goes; visible: its visible part;
    /// barTop: top of the control bar when it is showing (text subtitles move above it)
    private static func layoutSubtitles(_ events: [SubEvent], into subLayer: CALayer, bounds: CGRect, picture pictureRect: CGRect,
                                        visible vr: CGRect, scale: CGFloat, barTop: CGFloat?) {
        let st = SubtitleStyle.current
        for ev in events {
            // 图形字幕: 画布坐标 (左上原点) -> 视频区域 (左下原点)
            // ASS 的画布就是可见区域; PGS 等按完整画面定位 (裁剪填满时不变形, 超出的部分随画面一起被裁)
            var area = ev.canvasIsVisibleArea ? vr : pictureRect
            // PGS canvas (usually 16:9) differs from the picture (black bars cropped): cover the picture with the canvas at its own aspect, centered, not stretched.
            // Subtitles authored in the bars then fall outside the picture; they are moved back into the window below.
            if ev.keepCanvasAspect, ev.canvas.width > 0, ev.canvas.height > 0, area.width > 0, area.height > 0,
               abs((ev.canvas.width / ev.canvas.height) / (area.width / area.height) - 1) > 0.02 {
                let s = max(area.width / ev.canvas.width, area.height / ev.canvas.height)
                let w = ev.canvas.width * s, h = ev.canvas.height * s
                area = CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
            }
            for (img, r) in ev.images {
                let sx = area.width / ev.canvas.width, sy = area.height / ev.canvas.height
                let l = CALayer()
                l.contents = img
                var f = CGRect(x: area.minX + r.minX * sx, y: area.maxY - r.maxY * sy, width: r.width * sx, height: r.height * sy)
                // Size and position setting: bitmap subtitles (PGS / VobSub) only; ASS is sized and placed by libass itself
                if !ev.canvasIsVisibleArea { f = st.placeBitmap(f, picture: vr) }
                if ev.keepCanvasAspect || !ev.canvasIsVisibleArea {   // keep inside the window (against the picture edge when there are no bars)
                    if f.minY < bounds.minY { f.origin.y = bounds.minY }
                    if f.maxY > bounds.maxY { f.origin.y = bounds.maxY - f.height }
                }
                l.frame = f
                subLayer.addSublayer(l)
            }
            // 文本字幕: 底部居中, 字号随视频高度缩放; 字号、颜色、效果、位置见 SubtitleStyle (设置里改)
            if let text = ev.text {
                let size = max(14, vr.height * 0.045 * st.scale)
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium),
                    .foregroundColor: st.nsColor,
                    .paragraphStyle: style,
                ]
                let attr = Self.styledSubtitle(text, size: size, attrs: attrs)
                let maxW = vr.width * 0.9
                let br = attr.boundingRect(with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading])
                let h = ceil(br.height) + 4
                let t = CATextLayer()
                t.string = attr
                t.isWrapped = true
                t.alignmentMode = .center
                t.contentsScale = scale
                if st.look != .box {
                    t.shadowColor = NSColor.black.cgColor
                    t.shadowOpacity = 1
                    t.shadowRadius = st.look == .outline ? max(1, size * 0.03) : max(1.5, size * 0.06)
                    t.shadowOffset = .zero
                }
                // 控制条显示时字幕上移, 不被挡住
                var y = vr.minY + vr.height * st.raise / 100
                if let barTop { y = max(y, barTop + 8) }
                y = min(max(y, bounds.minY + 4), vr.maxY - h)   // negative positions go into the bar below the picture, not off screen
                t.frame = CGRect(x: vr.midX - maxW / 2, y: y, width: maxW, height: h)
                if st.look == .outline {
                    // 描边: 底下一层只画粗黑边, 上面再盖正常文字 (直接给文字加描边, 中文笔画重叠处会露出断线)
                    var o = attrs
                    o[.foregroundColor] = NSColor.clear
                    o[.strokeColor] = NSColor.black
                    o[.strokeWidth] = 14.0   // 正值 = 只描边, 字号的百分比; 露在字外面的是一半
                    let ol = CATextLayer()
                    ol.string = Self.styledSubtitle(text, size: size, attrs: o)
                    ol.isWrapped = true
                    ol.alignmentMode = .center
                    ol.contentsScale = scale
                    ol.frame = t.frame
                    subLayer.addSublayer(ol)
                }
                if st.look == .box {   // 底框只包住文字 (多行时按最宽的一行)
                    let padX = size * 0.4, padY = size * 0.15
                    let box = CALayer()
                    box.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
                    box.cornerRadius = size * 0.2
                    let w = min(maxW, ceil(br.width)) + padX * 2
                    box.frame = CGRect(x: vr.midX - w / 2, y: y - padY, width: w, height: h + padY * 2 - 4)
                    subLayer.addSublayer(box)
                }
                subLayer.addSublayer(t)
            }
        }
    }

    /// 带 SubMark 标记的字幕文字 -> 富文本: 斜体段用倾斜的字体矩阵 (中文字体没有斜体字形, 这样中英文都能斜), 粗体段换粗字重
    static func styledSubtitle(_ text: String, size: CGFloat, attrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for r in SubMark.runs(text) {
            var a = attrs
            var font = NSFont.systemFont(ofSize: size, weight: r.bold ? .bold : .medium)
            if r.italic {
                // The matrix only slants; size sets the point size (NSFont textTransform would multiply by the size again and make glyphs huge)
                var m = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
                font = CTFontCreateWithFontDescriptor(font.fontDescriptor as CTFontDescriptor, size, &m) as NSFont
            }
            a[.font] = font
            out.append(NSAttributedString(string: r.text, attributes: a))
        }
        // 去掉首尾空白 (标记字符可能把空白隔在 trim 之外)
        let str = out.string as NSString
        var lo = 0, hi = str.length
        while lo < hi, let u = UnicodeScalar(str.character(at: lo)), CharacterSet.whitespacesAndNewlines.contains(u) { lo += 1 }
        while hi > lo, let u = UnicodeScalar(str.character(at: hi - 1)), CharacterSet.whitespacesAndNewlines.contains(u) { hi -= 1 }
        return out.attributedSubstring(from: NSRange(location: lo, length: hi - lo))
    }

    // MARK: 键盘 / 鼠标 / 拖放

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        if delegate?.playerViewKeyDown(e) != true { super.keyDown(with: e) }
    }

    override func mouseDown(with e: NSEvent) {
        if e.clickCount == 2 { delegate?.playerViewToggleFullScreen() }
    }

    // MARK: Scroll and pinch
    // Vertical scroll: volume. Horizontal scroll (two-finger swipe): seek. Pinch: resize the window.
    // Directions follow the fingers whatever the "natural scrolling" setting: up = louder, right = forward.
    // A trackpad gesture keeps the axis it started on; the inertia after the fingers lift is ignored.

    private enum ScrollAxis { case undecided, volume, seek }
    private var scrollAxis = ScrollAxis.undecided
    private var scrollTravel = CGPoint.zero
    private var seekOwed = 0.0                   // seconds scrolled but not yet sent
    private var volumeOwed = 0.0                 // volume scrolled but not yet sent
    private var lastScrollSeek: CFAbsoluteTime = 0

    override func scrollWheel(with e: NSEvent) {
        guard hasMedia else { super.scrollWheel(with: e); return }
        guard e.momentumPhase.isEmpty else { return }
        let natural = e.isDirectionInvertedFromDevice
        let up = Double(natural ? -e.scrollingDeltaY : e.scrollingDeltaY)
        let right = Double(natural ? e.scrollingDeltaX : -e.scrollingDeltaX)
        if e.hasPreciseScrollingDeltas && e.phase.isEmpty {
            // Smooth-scrolling mouse: pixel deltas but no gesture phases, so each event stands alone
            if abs(up) >= abs(right) { scrollVolume(up) } else { seekOwed += right * 0.1; flushScrollSeek(force: false) }
        } else if e.hasPreciseScrollingDeltas {
            if e.phase.contains(.began) || e.phase.contains(.mayBegin) { scrollAxis = .undecided; scrollTravel = .zero; seekOwed = 0; volumeOwed = 0 }
            if scrollAxis == .undecided {
                scrollTravel.x += CGFloat(right); scrollTravel.y += CGFloat(up)
                guard max(abs(scrollTravel.x), abs(scrollTravel.y)) >= 4 else { return }
                scrollAxis = abs(scrollTravel.y) >= abs(scrollTravel.x) ? .volume : .seek
            }
            if scrollAxis == .volume {
                scrollVolume(up)
            } else {
                seekOwed += right * 0.1                                                  // 100 pt = 10 s
                flushScrollSeek(force: e.phase.contains(.ended))
            }
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) { scrollAxis = .undecided }
        } else if abs(up) >= abs(right) {
            if up != 0 { delegate?.playerViewAdjustVolume(by: up > 0 ? 0.05 : -0.05) }   // one wheel notch
        } else {
            delegate?.playerViewSkip(right > 0 ? 5 : -5)
        }
    }

    /// 250 pt of scrolling for the 0…100 % range; the volume moves in whole percent
    private func scrollVolume(_ points: Double) {
        volumeOwed += points * 0.004
        guard abs(volumeOwed) >= 0.01 else { return }
        let d = (volumeOwed * 100).rounded(.towardZero) / 100
        volumeOwed -= d
        delegate?.playerViewAdjustVolume(by: Float(d))
    }

    /// Seeks are sent a few times a second at most, each for the distance scrolled since the last one
    private func flushScrollSeek(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        guard abs(seekOwed) >= 1, force || now - lastScrollSeek >= 0.15 else { return }
        lastScrollSeek = now
        delegate?.playerViewSkip(seekOwed)
        seekOwed = 0
    }

    /// Scripted tests (--do testScroll… / testHoverPreview): the same code paths as real input, without moving the user's pointer
    func testScroll(up: Double, right: Double) {
        let phases: [(NSEvent.Phase, Double)] = [(.began, 0), (.changed, 0.5), (.changed, 0.5), (.ended, 0)]
        for (phase, share) in phases {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(up * share), wheel2: Int32(-right * share), wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            if let e = NSEvent(cgEvent: cg) { scrollWheel(with: e) }
        }
    }
    func testHover(fraction f: Double) {
        showControls()
        showHover((f, scrub.bounds.width * CGFloat(f)))
    }
    var previewShown: Bool { !hoverPreview.isHidden && hoverPreview.layer?.contents != nil }

    override func magnify(with e: NSEvent) {
        guard hasMedia else { super.magnify(with: e); return }
        delegate?.playerViewMagnify(by: 1 + e.magnification)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.mediaURL(from: sender.draggingPasteboard) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = Self.mediaURL(from: sender.draggingPasteboard) else { return false }
        delegate?.playerViewOpen(url)
        return true
    }

    /// 剪贴板/拖放里的文件或网络地址 (例如从浏览器拖来的链接)
    static func mediaURL(from pb: NSPasteboard) -> URL? {
        if let u = (pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL])?.first, NetSource.isSupported(u) { return u }
        if let s = pb.string(forType: .string), s.contains("://"), let u = NetSource.parse(s) { return u }
        return nil
    }
}

func formatTime(_ t: Double) -> String {
    let s = max(0, Int(t.isFinite ? t : 0))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}
