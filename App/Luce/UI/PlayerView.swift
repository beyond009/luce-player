// Player window content view: video layer + subtitle layer + info panel + messages + floating controls.
// Controls/info panel/empty subtitle layer are truly hidden (isHidden) when not needed, so in full screen the system can send video straight to the display and save power.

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
    func playerViewSkipSegment()
    func playerViewPrevious()
    func playerViewNext()
    func playerViewSetVolume(_ v: Float)
    func playerViewTogglePiP()
    func playerViewAdjustVolume(by d: Float)
    func playerViewMagnify(by factor: CGFloat)
    func playerViewQuickSettings()
}

/// Aspect ratio: automatic (from the file), forced ratio, crop to fill the window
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
    /// Audio-only files: cover art (a music-note icon when there is none) and title
    private let artLayer = CALayer()
    private let artTitle = NSTextField(labelWithString: "")
    /// Pixel size of the picture (ASS subtitles are laid out to it)
    var videoSize = CGSize(width: 16, height: 9)
    /// Display size: pixel aspect ratio and rotation applied; nil = same as videoSize
    var displaySize: CGSize? { didSet { needsLayout = true } }
    /// Counter-clockwise rotation for display (0 / ±90 / 180)
    var rotation = 0 { didSet { needsLayout = true } }
    var aspectMode: AspectMode = .auto {
        didSet { needsLayout = true; layoutSubtreeIfNeeded(); showSubtitles(lastSubs, second: lastSecond, primaryOn: lastPrimaryOn) }
    }

    let infoLabel = NSTextField(labelWithString: "")
    /// Under the info panel; shown and hidden with it (setInfoVisible)
    let infoCopyButton = NSButton(title: String(localized: "复制诊断信息"), target: nil, action: nil)
    private let toastBox = NSView()
    private let toastLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: String(localized: "将视频文件拖到这里，或按 ⌘O 打开\n按 ⇧⌘O 打开网络地址"))
    private let busyBox = NSVisualEffectView()   // Spinner + text on a dark rounded background, readable on bright pictures too
    private let spinner = NSProgressIndicator()
    private let busyLabel = NSTextField(labelWithString: "")
    private var busySpinning = true

    // Controls: top row progress (time | progress bar | duration/remaining), bottom row buttons (volume | back play forward | audio subtitles PiP full screen)
    private let bar = ControlBar()
    /// Where the user dragged the control bar, from its usual place at the bottom centre; kept between launches
    private var barOffset = NSPointFromString(UserDefaults.standard.string(forKey: "controlBarOffset") ?? "") {
        didSet { UserDefaults.standard.set(NSStringFromPoint(barOffset), forKey: "controlBarOffset") }
    }
    private var barDragStart: CGPoint?
    private let playButton = NSButton()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private var showTrackButtons = false
    private let scrub = ScrubBar()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let audioButton = NSButton()
    private let subButton = NSButton()
    private let quickButton = NSButton()
    /// The quick settings panel is anchored here
    var quickSettingsAnchor: NSView { quickButton }
    /// While the quick settings panel is open the controls stay up (it is anchored to them)
    var holdControls = false
    private let pipButton = NSButton()
    private let fullButton = NSButton()
    private let volumeButton = NSButton()
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    /// Time bubble while hovering over the progress bar
    private let hoverBubbleBox = NSView()
    private let hoverBubble = NSTextField(labelWithString: "")
    /// Picture at the hovered time, above the bubble (hidden until one arrives)
    private let hoverPreview = NSView()
    private let skipBox = NSVisualEffectView()
    private let skipTitle = NSTextField(labelWithString: "")
    private let skipIcon = NSImageView()
    private let skipButton = NSButton()
    /// Supplies preview pictures (time in seconds, answer on the main thread); nil = no previews for this source
    var previewSource: ((Double, @escaping (CGImage?) -> Void) -> Void)? {
        didSet { if previewSource == nil { hoverPreview.isHidden = true; hoverBubbleBox.isHidden = true } }
    }
    /// Top gradient + title (the title bar hides its title; it shows here while the controls are up)
    private let topShade = CAGradientLayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let emptyIcon = NSImageView()
    private let recentList = RecentList()
    private var duration: Double = 0
    private var currentTime: Double = 0
    private var showRemaining = UserDefaults.standard.bool(forKey: "playerShowRemaining")
    private var volumeBeforeMute: Float = 1
    /// Chapters (start seconds, title), for progress-bar ticks and hover hints
    var chapterMarks: [(start: Double, title: String)] = [] { didSet { updateChapterTicks() } }
    var title: String = "" { didSet { titleLabel.stringValue = title } }

    private var hideTimer: Timer?
    private var controlsVisible = true
    private var tracking: NSTrackingArea?
    private var toastTimer: Timer?
    private var lastSubs: [SubEvent] = []
    private var lastSecond: [SubEvent] = []
    private var lastPrimaryOn = true

    var hasMedia = false {
        didSet {
            emptyLabel.isHidden = hasMedia; emptyIcon.isHidden = hasMedia
            if hasMedia { showControls() } else { hoverBubbleBox.isHidden = true; hoverPreview.isHidden = true; setControlsVisible(true, animated: false); recentList.reload() }
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true   // Picture beyond the window when cropping to fill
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
        infoCopyButton.bezelStyle = .inline
        infoCopyButton.controlSize = .small
        infoCopyButton.font = .systemFont(ofSize: 11)
        infoCopyButton.appearance = NSAppearance(named: .darkAqua)
        infoCopyButton.toolTip = String(localized: "复制格式、解码和系统信息，用于报告问题。不含文件名和路径。")
        infoCopyButton.isHidden = true
        addSubview(infoCopyButton)

        toastBox.wantsLayer = true
        toastBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        toastBox.layer?.cornerRadius = 8
        toastBox.layer?.masksToBounds = true
        toastBox.isHidden = true
        addSubview(toastBox)
        toastLabel.font = .systemFont(ofSize: 14, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.drawsBackground = false
        toastBox.addSubview(toastLabel)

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
        setupSkipButton()
        registerForDraggedTypes([.fileURL, .URL, .string])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configureVideoLayer(_ l: AVSampleBufferDisplayLayer) {
        // Picture position and ratio come from pictureRect (pixel aspect ratio, forced ratio, crop to fill); the layer only stretches
        l.videoGravity = .resize
        // Defaults to false on macOS (AVPlayer asserts this itself); without it the display dims and sleeps during playback
        l.preventsDisplaySleepDuringVideoPlayback = true
        applyDynamicRange(l)
        placeVideoLayer(l)
        l.backgroundColor = NSColor.black.cgColor
    }

    /// Settings → HDR off: the system tone-maps the video to SDR. preferredDynamicRange only affects the layer it is set
    /// on, and the display layer draws video in sublayers it creates itself once frames arrive, so it is applied to the
    /// whole tree (again whenever the tree changes, see refreshDynamicRangeIfNeeded). On: each layer gets back the value
    /// it had (the display layer sets its own). macOS 26 and later; earlier systems have no equivalent, so the setting is hidden there.
    func applyDynamicRange(_ root: AVSampleBufferDisplayLayer? = nil) {
        guard #available(macOS 26.0, *) else { return }
        let hdr = Prefs.hdrOutput
        func apply(_ l: CALayer) {
            let id = ObjectIdentifier(l)
            if originalRange[id] == nil { originalRange[id] = l.preferredDynamicRange.rawValue }
            l.preferredDynamicRange = hdr ? CALayer.DynamicRange(rawValue: originalRange[id]!) : .standard
            for s in l.sublayers ?? [] { apply(s) }
        }
        apply(root ?? videoLayer)
    }
    private var originalRange: [ObjectIdentifier: String] = [:]

    private var layerCount = 0
    /// Called from the player's tick: reapplies the HDR setting when the display layer has added sublayers
    func refreshDynamicRangeIfNeeded() {
        func count(_ l: CALayer) -> Int { 1 + (l.sublayers ?? []).reduce(0) { $0 + count($1) } }
        let n = count(videoLayer)
        if n != layerCount { layerCount = n; applyDynamicRange() }
    }

    /// A new video layer for each opened file (a renderer can belong to only one synchronizer)
    func resetVideoLayer() -> AVSampleBufferDisplayLayer {
        let l = AVSampleBufferDisplayLayer()
        originalRange.removeAll()   // before configureVideoLayer, which records the new layer's own value
        layerCount = 0
        configureVideoLayer(l)
        layer?.replaceSublayer(videoLayer, with: l)
        videoLayer = l
        showSubtitles([])
        return l
    }

    // MARK: Controls

    private func setupBar() {
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 14
        bar.layer?.masksToBounds = true
        // Dragging the bar's background moves it (out of the way of subtitles); a double click puts it back
        bar.onDrag = { [weak self] delta in
            guard let self else { return }
            if let delta {
                let start = self.barDragStart ?? self.barOffset
                self.barDragStart = start
                self.barOffset = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
            } else {
                self.barDragStart = nil
                let f = self.bar.frame, d = self.defaultBarFrame
                self.barOffset = CGPoint(x: f.minX - d.minX, y: f.minY - d.minY)   // keep only the part that fits
            }
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
            self.showSubtitles(self.lastSubs, second: self.lastSecond, primaryOn: self.lastPrimaryOn)
        }
        bar.onReset = { [weak self] in
            guard let self else { return }
            self.barOffset = .zero
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
            self.showSubtitles(self.lastSubs, second: self.lastSecond, primaryOn: self.lastPrimaryOn)
        }
        addSubview(bar)

        symbolButton(playButton, "pause.fill", String(localized: "播放/暂停 (空格)"), #selector(playClicked))
        symbolButton(prevButton, "backward.end.fill", String(localized: "上一个 (P)"), #selector(prevClicked))
        symbolButton(nextButton, "forward.end.fill", String(localized: "下一个 (N)"), #selector(nextClicked))
        prevButton.isHidden = true
        nextButton.isHidden = true
        symbolButton(backButton, "gobackward.10", String(localized: "后退 10 秒 (←)"), #selector(backClicked))
        symbolButton(forwardButton, "goforward.10", String(localized: "前进 10 秒 (→)"), #selector(forwardClicked))
        symbolButton(audioButton, "speaker.wave.2.bubble", String(localized: "音轨 (A)"), #selector(audioClicked))
        symbolButton(subButton, "captions.bubble", String(localized: "字幕 (S)"), #selector(subClicked))
        symbolButton(quickButton, "slider.horizontal.3", String(localized: "快捷设置 (C)"), #selector(quickClicked))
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
        // Clicking the duration switches to remaining time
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

        hoverBubbleBox.wantsLayer = true
        hoverBubbleBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        hoverBubbleBox.layer?.cornerRadius = 5
        hoverBubbleBox.layer?.masksToBounds = true
        hoverBubbleBox.isHidden = true
        addSubview(hoverBubbleBox)
        hoverBubble.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        hoverBubble.textColor = .white
        hoverBubble.alignment = .center
        hoverBubble.drawsBackground = false
        hoverBubbleBox.addSubview(hoverBubble)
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

    private func setupSkipButton() {
        skipBox.material = .hudWindow
        skipBox.blendingMode = .withinWindow
        skipBox.state = .active
        skipBox.appearance = NSAppearance(named: .darkAqua)
        skipBox.wantsLayer = true
        skipBox.layer?.cornerRadius = 17
        skipBox.layer?.masksToBounds = true
        skipBox.layer?.borderWidth = 1
        skipBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        skipBox.isHidden = true
        addSubview(skipBox)

        skipTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        skipTitle.textColor = .white
        skipBox.addSubview(skipTitle)

        skipIcon.image = NSImage(systemSymbolName: "forward.end.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        skipIcon.contentTintColor = .white
        skipIcon.imageScaling = .scaleProportionallyDown
        skipBox.addSubview(skipIcon)

        skipButton.title = ""
        skipButton.image = nil
        skipButton.isBordered = false
        skipButton.bezelStyle = .regularSquare
        skipButton.target = self
        skipButton.action = #selector(skipSegmentClicked)
        skipBox.addSubview(skipButton)
    }

    /// Shows or hides the floating Skip Intro / Credits pill. Hidden when inactive for full-screen power efficiency.
    func setSkipPrompt(title: String?, toolTip: String? = nil) {
        guard let title else {
            if !skipBox.isHidden { skipBox.isHidden = true }
            return
        }
        if skipTitle.stringValue != title || skipBox.isHidden {
            skipTitle.stringValue = title
            skipButton.toolTip = toolTip
            skipBox.isHidden = false
            needsLayout = true
        }
    }

    var skipPromptVisible: Bool { !skipBox.isHidden }
    var skipPromptLabel: String { skipTitle.stringValue }
    var controlsAreVisible: Bool { controlsVisible }
    var onControlsVisibilityChanged: (() -> Void)?
    var isMouseOverSkipPrompt: Bool {
        guard !skipBox.isHidden, let w = window else { return false }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        return skipBox.frame.contains(p)
    }

    /// The skip interval can be changed in settings; the button icons and tooltips follow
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

    /// Whether Picture in Picture is available (not for audio-only)
    var pipAvailable = true { didSet { pipButton.isEnabled = pipAvailable; pipButton.alphaValue = pipAvailable ? 1 : 0.35 } }

    /// Shows both prev/next buttons when either neighbor exists; disables and dims the unavailable side.
    func setTrackNavigation(previous: String?, next: String?, isEpisode: Bool = false) {
        let show = previous != nil || next != nil
        showTrackButtons = show
        prevButton.isHidden = !show
        nextButton.isHidden = !show
        prevButton.isEnabled = previous != nil
        nextButton.isEnabled = next != nil
        prevButton.alphaValue = previous != nil ? 1 : 0.35
        nextButton.alphaValue = next != nil ? 1 : 0.35
        let prevBase = isEpisode ? String(localized: "上一集 (P)") : String(localized: "上一个 (P)")
        let nextBase = isEpisode ? String(localized: "下一集 (N)") : String(localized: "下一个 (N)")
        prevButton.toolTip = previous.map { "\(prevBase)\n\($0)" } ?? prevBase
        nextButton.toolTip = next.map { "\(nextBase)\n\($0)" } ?? nextBase
        needsLayout = true
    }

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
        guard let (f, x) = h, duration > 0 else { hoverBubbleBox.isHidden = true; hoverPreview.isHidden = true; return }
        let t = f * duration
        var text = formatTime(t)
        if let c = chapterMarks.last(where: { $0.start <= t + 0.01 }) { text += "  " + c.title }
        hoverBubble.stringValue = text
        hoverBubble.sizeToFit()
        let tw = ceil(hoverBubble.frame.width), th = ceil(hoverBubble.frame.height)
        let w = tw + 14, h: CGFloat = max(20, th + 6)
        let p = convert(CGPoint(x: x, y: scrub.bounds.maxY), from: scrub)
        // Preview picture next to the bubble, in the video's shape: at most 240 pt wide and 150 pt tall
        let shape = displaySize ?? videoSize
        let a = shape.width > 0 && shape.height > 0 ? shape.width / shape.height : 16.0 / 9
        let pw = min(240, 150 * a, bounds.width - 16), ph = pw / a
        // Above the bar; below it when the bar was dragged up to where there is no room above
        let above = previewSource == nil ? h + 6 : h + 6 + 4 + ph
        let up = bar.frame.maxY + above + 8 <= bounds.maxY || bar.frame.minY - above < bounds.minY + 8
        hoverBubbleBox.frame = CGRect(x: max(8, min(bounds.width - w - 8, p.x - w / 2)).rounded(),
                                      y: up ? bar.frame.maxY + 6 : bar.frame.minY - 6 - h, width: w, height: h)
        hoverBubble.frame = CGRect(x: 7, y: ((h - th) / 2).rounded(), width: tw, height: th)
        hoverBubbleBox.isHidden = false
        guard let previewSource else { return }
        hoverPreview.frame = CGRect(x: max(8, min(bounds.width - pw - 8, p.x - pw / 2)).rounded(),
                                    y: (up ? hoverBubbleBox.frame.maxY + 4 : hoverBubbleBox.frame.minY - 4 - ph).rounded(),
                                    width: pw.rounded(), height: ph.rounded())
        previewSource(t) { [weak self] img in
            guard let self, let img, !self.hoverBubbleBox.isHidden else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.hoverPreview.layer?.contents = img
            CATransaction.commit()
            self.hoverPreview.isHidden = false
        }
    }

    /// Audio-only: shows the cover (music-note icon when data is nil) and title; show = false hides it (when playing video)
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

        // Start page: icon, hint text, recently played below (not shown if the window is too short)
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
        let lx: CGFloat = busySpinning ? 40 : 16   // Text moves left when there is no spinner
        let bw = lx + lw + 16
        busyBox.frame = CGRect(x: ((bounds.width - bw) / 2).rounded(), y: ((bounds.height - bh) / 2).rounded(), width: bw, height: bh)
        spinner.frame = CGRect(x: 14, y: (bh - 16) / 2, width: 16, height: 16)
        busyLabel.frame = CGRect(x: lx, y: ((bh - busyLabel.frame.height) / 2).rounded(), width: lw, height: busyLabel.frame.height)

        // Controls: two rows, width follows the window, at most 820
        let w = defaultBarFrame.width, h = defaultBarFrame.height
        bar.frame = placedBar(offset: barOffset)
        let pad: CGFloat = 16, tw: CGFloat = 64
        // Top row: time | progress bar | duration
        let topY: CGFloat = h - 30
        timeLabel.frame = CGRect(x: pad, y: topY + 3, width: tw, height: 14)
        durationLabel.frame = CGRect(x: w - pad - tw, y: topY + 3, width: tw, height: 14)
        scrub.frame = CGRect(x: timeLabel.frame.maxX + 4, y: topY, width: durationLabel.frame.minX - timeLabel.frame.maxX - 8, height: 20)
        // Bottom row
        let row = ControlBarLayout.compute(width: w, showTrackButtons: showTrackButtons)
        volumeButton.frame = row.volumeButton
        volumeSlider.frame = row.volumeSlider
        prevButton.frame = row.prev
        backButton.frame = row.back
        playButton.frame = row.play
        forwardButton.frame = row.forward
        nextButton.frame = row.next
        fullButton.frame = row.full
        pipButton.frame = row.pip
        quickButton.frame = row.quick
        subButton.frame = row.sub
        audioButton.frame = row.audio

        topShade.frame = CGRect(x: 0, y: bounds.height - 80, width: bounds.width, height: 80)
        titleLabel.frame = CGRect(x: 90, y: bounds.height - 26, width: max(0, bounds.width - 180), height: 17)

        infoLabel.sizeToFit()
        infoLabel.frame.origin = CGPoint(x: 16, y: bounds.height - infoLabel.frame.height - 40)
        infoCopyButton.sizeToFit()
        // Nothing open: the panel is empty, and a lone button would look stray
        infoCopyButton.isHidden = infoLabel.isHidden || infoLabel.stringValue.isEmpty
        infoCopyButton.frame.origin = CGPoint(x: 16, y: infoLabel.frame.minY - infoCopyButton.frame.height - 6)
        if !toastBox.isHidden {
            toastLabel.sizeToFit()
            let tw = ceil(toastLabel.frame.width), th = ceil(toastLabel.frame.height)
            let bw = tw + 24, bh = th + 12
            toastBox.frame = CGRect(x: ((bounds.width - bw) / 2).rounded(), y: (bounds.height - 90).rounded(), width: bw, height: bh)
            toastLabel.frame = CGRect(x: 12, y: ((bh - th) / 2).rounded(), width: tw, height: th)
        }

        if !skipBox.isHidden {
            skipTitle.sizeToFit()
            let padX: CGFloat = 15, gap: CGFloat = 7, iconSide: CGFloat = 13, bh: CGFloat = 34
            let tw = ceil(skipTitle.frame.width), th = ceil(skipTitle.frame.height)
            let bw = padX + tw + gap + iconSide + padX
            let x = max(16, bounds.width - bw - 24)
            var y: CGFloat = 28
            if controlsVisible && !bar.isHidden && bar.frame.maxX > x - 16 && bar.frame.minY < y + bh + 12 {
                y = bar.frame.maxY + 14
            }
            y = min(y, max(28, bounds.height - bh - 44))
            skipBox.layer?.cornerRadius = bh / 2
            skipBox.frame = CGRect(x: x.rounded(), y: y.rounded(), width: bw.rounded(), height: bh)
            skipTitle.frame = CGRect(x: padX, y: ((bh - th) / 2).rounded(), width: tw, height: th)
            skipIcon.frame = CGRect(x: padX + tw + gap, y: ((bh - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
            skipButton.frame = skipBox.bounds
        }
    }

    /// The control bar's usual place: bottom centre, width follows the window, at most 820
    private var defaultBarFrame: CGRect {
        let w = min(bounds.width - 32, 820), h: CGFloat = 76
        return CGRect(x: ((bounds.width - w) / 2).rounded(), y: 16, width: w, height: h)
    }

    /// The bar moved by a drag offset, kept inside the view (and below the title bar)
    private func placedBar(offset: CGPoint) -> CGRect {
        var f = defaultBarFrame.offsetBy(dx: offset.x.rounded(), dy: offset.y.rounded())
        let top = bounds.maxY - (window?.styleMask.contains(.fullScreen) == true ? 8 : 32)
        f.origin.x = max(bounds.minX + 8, min(f.origin.x, bounds.maxX - 8 - f.width))
        f.origin.y = max(bounds.minY + 8, min(f.origin.y, top - f.height))
        return f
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
    @objc private func skipSegmentClicked() { delegate?.playerViewSkipSegment() }
    @objc private func prevClicked() { delegate?.playerViewPrevious() }
    @objc private func nextClicked() { delegate?.playerViewNext() }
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
    @objc private func quickClicked() { delegate?.playerViewQuickSettings() }
    @objc private func audioClicked() {
        guard let m = delegate?.playerViewAudioMenu() else { return }
        m.popUp(positioning: nil, at: CGPoint(x: 0, y: audioButton.bounds.height + 6), in: audioButton)
    }
    @objc private func subClicked() {
        guard let m = delegate?.playerViewSubtitleMenu() else { return }
        m.popUp(positioning: nil, at: CGPoint(x: 0, y: subButton.bounds.height + 6), in: subButton)
    }

    // MARK: Auto-hide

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
            guard let self, self.hasMedia, self.delegate?.playerViewIsPlaying == true, !self.holdControls else { return }
            // Not hidden while the mouse rests on the controls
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
        onControlsVisibilityChanged?()
        defer { showSubtitles(lastSubs, second: lastSecond, primaryOn: lastPrimaryOn) }   // Subtitles move up and down with the controls
        let titlebar = window?.standardWindowButton(.closeButton)?.superview
        if v {
            bar.isHidden = false
            titleLabel.isHidden = !hasMedia
            topShade.opacity = hasMedia ? 1 : 0
            needsLayout = true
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
                self.bar.isHidden = true   // Truly hidden, not just transparent
                self.titleLabel.isHidden = true
                self.hoverBubbleBox.isHidden = true
                self.hoverPreview.isHidden = true
                self.needsLayout = true
                self.showSubtitles(self.lastSubs, second: self.lastSecond, primaryOn: self.lastPrimaryOn)
                if self.window?.styleMask.contains(.fullScreen) == true { NSCursor.setHiddenUntilMouseMoves(true) }
            })
        }
    }

    // MARK: Messages

    /// Opening/buffering: spinner and text in the middle of the screen; nil hides it. spinning = false shows only text (e.g. errors)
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

    func setInfoVisible(_ visible: Bool) {
        infoLabel.isHidden = !visible
        needsLayout = true   // layout() shows the copy button with a non-empty panel
    }

    func showToast(_ text: String, seconds: TimeInterval = 2.5) {
        toastLabel.stringValue = text
        toastBox.isHidden = false
        needsLayout = true
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.toastBox.isHidden = true
        }
    }

    // MARK: Subtitles

    /// Aspect ratio the picture should be shown at (rotation applied)
    var pictureAspect: CGSize {
        if let r = aspectMode.ratio { return CGSize(width: r, height: 1) }
        let s = displaySize ?? videoSize
        return s.width > 0 && s.height > 0 ? s : CGSize(width: 16, height: 9)
    }

    /// Area the picture occupies (larger than the view when cropping to fill; the excess is cropped)
    var pictureRect: CGRect {
        let a = pictureAspect
        if aspectMode == .fill {
            let scale = max(bounds.width / a.width, bounds.height / a.height)
            let w = a.width * scale, h = a.height * scale
            return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        }
        return AVMakeRect(aspectRatio: a, insideRect: bounds)
    }

    /// Subtitle layout area: the visible part of the picture
    var videoRect: CGRect { pictureRect.intersection(bounds) }

    private func placeVideoLayer(_ l: CALayer) {
        let r = pictureRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // When rotated by 90°, the layer is laid out at the unrotated size and then rotated about its centre
        let sideways = rotation % 180 != 0
        l.setAffineTransform(.identity)
        l.bounds = CGRect(x: 0, y: 0, width: sideways ? r.height : r.width, height: sideways ? r.width : r.height)
        l.position = CGPoint(x: r.midX, y: r.midY)
        l.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
        CATransaction.commit()
    }

    /// events: the main subtitle (text, ASS or bitmap). second: the second subtitle's text events, drawn above the main
    /// one (or at the top). primaryOn: a main subtitle track is selected; when it is off the second takes its place
    func showSubtitles(_ events: [SubEvent], second: [SubEvent] = [], primaryOn: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lastSubs = events
        lastSecond = second
        lastPrimaryOn = primaryOn
        subLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        subLayer.isHidden = events.isEmpty && second.isEmpty   // No empty layer when there are no subtitles
        let barFrame: CGRect? = controlsVisible && !bar.isHidden ? bar.frame : nil
        let topLimit: CGFloat? = controlsVisible ? bounds.maxY - 44 : nil   // below the title while it shows
        Self.layoutSubtitles(events, second: second, primaryOn: primaryOn, into: subLayer, bounds: bounds, picture: pictureRect,
                             visible: videoRect, scale: window?.backingScaleFactor ?? 2, bar: barFrame, topLimit: topLimit)
        CATransaction.commit()
    }

    /// Subtitles drawn over a picture of the given size (screenshots), laid out as on screen with the picture filling the view
    static func subtitleOverlay(_ events: [SubEvent], second: [SubEvent] = [], primaryOn: Bool = true, size: CGSize) -> CGImage? {
        guard !events.isEmpty || !second.isEmpty, size.width >= 1, size.height >= 1 else { return nil }
        let rect = CGRect(origin: .zero, size: size)
        let root = CALayer()
        root.frame = rect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutSubtitles(events, second: second, primaryOn: primaryOn, into: root, bounds: rect, picture: rect, visible: rect,
                        scale: 1, bar: nil, topLimit: nil)
        CATransaction.commit()
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        root.render(in: ctx)
        return ctx.makeImage()
    }

    /// Lays out subtitle layers. bounds: the view; picture: where the whole picture goes; visible: its visible part;
    /// bar: the control bar when it is showing (text subtitles it would cover move above it); topLimit: lowest edge of the
    /// title area when it is showing (a second subtitle at the top stays below it)
    private static func layoutSubtitles(_ events: [SubEvent], second: [SubEvent], primaryOn: Bool, into subLayer: CALayer,
                                        bounds: CGRect, picture pictureRect: CGRect, visible vr: CGRect, scale: CGFloat,
                                        bar: CGRect?, topLimit: CGFloat?) {
        let st = SubtitleStyle.current
        // Top of the main subtitle's lower block (text lines, and bitmap / ASS images in the lower half): the second
        // subtitle goes above it
        var primaryTop: CGFloat?
        func noteLower(_ f: CGRect) { if f.midY < vr.midY { primaryTop = max(primaryTop ?? f.maxY, f.maxY) } }
        // Where a main text line starts: the position setting, kept above the control bar and inside the window
        func baseY(_ h: CGFloat) -> CGFloat {
            var y = vr.minY + vr.height * st.raise / 100
            if let bar, y < bar.maxY + 8, y + h > bar.minY - 4 { y = bar.maxY + 8 }
            return min(max(y, bounds.minY + 4), vr.maxY - h)   // negative positions go into the bar below the picture, not off screen
        }
        for ev in events {
            // Bitmap subtitles: canvas coordinates (origin top left) -> video area (origin bottom left)
            // The ASS canvas is the visible area; PGS etc. are placed on the full picture (not distorted when cropping to fill; the excess is cropped with the picture)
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
                if let lt = ev.lowerTop {
                    // ASS: only the lower block counts (a sign at the top of the picture is part of the same image)
                    let sy = area.height / ev.canvas.height
                    primaryTop = max(primaryTop ?? 0, area.maxY - lt * sy)
                } else if ev.canvasIsVisibleArea {
                    // ASS with nothing in the lower half: only signs, the second subtitle keeps its usual place
                } else {
                    noteLower(f)
                }
            }
            // Text subtitles: bottom centre, size scales with video height; size, colour, effects and position are in SubtitleStyle (changed in settings)
            if let text = ev.text {
                let f = addText(text, style: st, visible: vr, scale: scale, into: subLayer, place: baseY)
                noteLower(f)
            }
        }

        // Second subtitle: one block of plain text, above the main block or at the top of the picture
        let lines = second.compactMap(\.text).filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        let st2 = SubtitleStyle.second
        let gap = max(4, vr.height * 0.012)
        addText(lines.joined(separator: "\n"), style: st2, visible: vr, scale: scale, into: subLayer) { h in
            if SubtitleStyle.secondPlacement == .top {
                var top = vr.maxY - vr.height * 0.04
                if let topLimit { top = min(top, topLimit) }
                return max(top - h, bounds.minY + 4)
            }
            guard primaryOn else { return baseY(h) }
            // Above the main subtitle as it is now, and never lower than above a one-line main subtitle, so the second
            // one does not jump down whenever the main one is briefly empty
            let oneLine = baseY(lineHeight(style: st, visible: vr)) + lineHeight(style: st, visible: vr)
            let y = max(primaryTop ?? oneLine, oneLine) + gap
            return min(y, vr.maxY - h)
        }
    }

    /// Font size of text subtitles for a style: 4.5 % of the visible picture height at 100 %
    private static func fontSize(_ st: SubtitleStyle, _ vr: CGRect) -> CGFloat { max(14, vr.height * 0.045 * st.scale) }

    /// Height of one line of text subtitle, as addText lays it out
    private static func lineHeight(style st: SubtitleStyle, visible vr: CGRect) -> CGFloat {
        let size = fontSize(st, vr)
        let r = NSAttributedString(string: "Ag", attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium)])
            .boundingRect(with: CGSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(r.height) + 4
    }

    /// Draws one text subtitle block, centred, with the style's size, colour and look. place: the text block's
    /// height -> its bottom edge. Returns the block's frame.
    @discardableResult
    private static func addText(_ text: String, style st: SubtitleStyle, visible vr: CGRect, scale: CGFloat, into subLayer: CALayer,
                                place: (CGFloat) -> CGFloat) -> CGRect {
        let size = fontSize(st, vr)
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
        let y = place(h)
        t.frame = CGRect(x: vr.midX - maxW / 2, y: y, width: maxW, height: h)
        if st.look == .outline {
            // Outline: the lower layer draws only a thick black edge and normal text goes on top (stroking the text directly shows breaks where Chinese strokes overlap)
            var o = attrs
            o[.foregroundColor] = NSColor.clear
            o[.strokeColor] = NSColor.black
            o[.strokeWidth] = 14.0   // Positive = stroke only, as a percentage of the font size; half of it shows outside the glyph
            let ol = CATextLayer()
            ol.string = Self.styledSubtitle(text, size: size, attrs: o)
            ol.isWrapped = true
            ol.alignmentMode = .center
            ol.contentsScale = scale
            ol.frame = t.frame
            subLayer.addSublayer(ol)
        }
        if st.look == .box {   // The background box covers only the text (for several lines, the widest one)
            let padX = size * 0.4, padY = size * 0.15
            let box = CALayer()
            box.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
            box.cornerRadius = size * 0.2
            let w = min(maxW, ceil(br.width)) + padX * 2
            box.frame = CGRect(x: vr.midX - w / 2, y: y - padY, width: w, height: h + padY * 2 - 4)
            subLayer.addSublayer(box)
        }
        subLayer.addSublayer(t)
        return t.frame
    }

    /// Subtitle text with SubMark markers -> attributed string: italic runs use a slanted font matrix (Chinese fonts have no italic glyphs; this slants both Chinese and Latin), bold runs a heavier weight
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
        // Trim leading/trailing whitespace (marker characters can shield whitespace from trim)
        let str = out.string as NSString
        var lo = 0, hi = str.length
        while lo < hi, let u = UnicodeScalar(str.character(at: lo)), CharacterSet.whitespacesAndNewlines.contains(u) { lo += 1 }
        while hi > lo, let u = UnicodeScalar(str.character(at: hi - 1)), CharacterSet.whitespacesAndNewlines.contains(u) { hi -= 1 }
        return out.attributedSubstring(from: NSRange(location: lo, length: hi - lo))
    }

    // MARK: Keyboard / mouse / drag and drop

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

    private var scrollGesture = ScrollGesture()   // the rules are in ScrollGesture.swift

    override func scrollWheel(with e: NSEvent) {
        guard hasMedia else { super.scrollWheel(with: e); return }
        guard e.momentumPhase.isEmpty else { return }
        let natural = e.isDirectionInvertedFromDevice
        let phase: ScrollGesture.Phase = e.phase.isEmpty ? .none
            : e.phase.contains(.began) || e.phase.contains(.mayBegin) ? .began
            : e.phase.contains(.ended) || e.phase.contains(.cancelled) ? .ended : .changed
        switch scrollGesture.handle(up: Double(natural ? -e.scrollingDeltaY : e.scrollingDeltaY),
                                    right: Double(natural ? e.scrollingDeltaX : -e.scrollingDeltaX),
                                    precise: e.hasPreciseScrollingDeltas, phase: phase, now: CFAbsoluteTimeGetCurrent()) {
        case .volume(let d): delegate?.playerViewAdjustVolume(by: d)
        case .seek(let s): delegate?.playerViewSkip(s)
        case nil: break
        }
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
    func testClickPrev() { if !prevButton.isHidden && prevButton.isEnabled { prevButton.performClick(nil) } }
    func testClickNext() { if !nextButton.isHidden && nextButton.isEnabled { nextButton.performClick(nil) } }
    func testClickSkip() { if !skipBox.isHidden { skipButton.performClick(nil) } }
    var testNavSummary: String {
        layoutSubtreeIfNeeded()
        var items: [NSView] = [volumeButton, volumeSlider, backButton, playButton, forwardButton,
                               audioButton, subButton, quickButton, pipButton, fullButton]
        if !prevButton.isHidden { items.append(prevButton) }
        if !nextButton.isHidden { items.append(nextButton) }
        var hasOverlap = false
        for i in 0..<items.count {
            for j in (i + 1)..<items.count {
                if items[i].frame.intersects(items[j].frame) { hasOverlap = true }
            }
        }
        return "shown=\(showTrackButtons) prev=\(prevButton.isEnabled) next=\(nextButton.isEnabled) overlap=\(hasOverlap) w=\(Int(bounds.width)) barW=\(Int(bar.frame.width))"
    }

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

    /// Files or network addresses from the clipboard / a drop (e.g. a link dragged from a browser)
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

/// The control bar's background: dragging it moves the bar (onDrag gets the distance from where the drag started,
/// then nil when it ends); a double click puts it back (onReset). Buttons and sliders on it keep their own clicks.
final class ControlBar: NSVisualEffectView {
    var onDrag: ((CGPoint?) -> Void)?
    var onReset: (() -> Void)?
    private var start: CGPoint?

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with e: NSEvent) {
        if e.clickCount == 2 { start = nil; onReset?(); return }
        start = e.locationInWindow
    }
    override func mouseDragged(with e: NSEvent) {
        guard let start else { return }
        onDrag?(CGPoint(x: e.locationInWindow.x - start.x, y: e.locationInWindow.y - start.y))
    }
    override func mouseUp(with e: NSEvent) {
        if start != nil { onDrag?(nil) }
        start = nil
    }
}
