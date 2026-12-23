// Settings window (⌘,): Playback, Audio & Subtitles, Library pages. Options are kept in UserDefaults (see Prefs.swift).

import AppKit

@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let tabs = SettingsTabs()
        tabs.tabStyle = .toolbar
        tabs.addTabViewItem(Self.tab(PlaybackSettings(), String(localized: "settings.playback", defaultValue: "播放"), "play.rectangle"))
        tabs.addTabViewItem(Self.tab(AudioSubtitleSettings(), String(localized: "音频和字幕"), "captions.bubble"))
        tabs.addTabViewItem(Self.tab(LibrarySettings(), String(localized: "片库"), "books.vertical"))
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        super.init(window: w)
        tabs.updateTitle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func tab(_ vc: NSViewController, _ title: String, _ symbol: String) -> NSTabViewItem {
        vc.title = title   // The window title follows the content view controller's title; a page without one shows "Untitled"
        let t = NSTabViewItem(viewController: vc)
        t.label = title
        t.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return t
    }

    /// page: 0 Playback, 1 Audio & Subtitles, 2 Library
    func show(page: Int) {
        (window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = page
        show()
    }

    func show() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// The window title follows the current page name (toolbar-style tabs do not set it themselves)
@MainActor
private final class SettingsTabs: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        updateTitle()
    }

    func updateTitle() {
        guard selectedTabViewItemIndex >= 0, selectedTabViewItemIndex < tabViewItems.count else { return }
        let label = tabViewItems[selectedTabViewItemIndex].label
        title = label
        view.window?.title = label
    }
}

// MARK: Shared widgets

@MainActor
class SettingsPage: NSViewController {
    let grid = NSGridView()
    /// Margins and minimum width: the Settings window's; the quick settings panel uses tighter ones
    var topMargin: CGFloat = 24, sideMargin: CGFloat = 32, minWidth: CGFloat = 480

    override func loadView() {
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: v.topAnchor, constant: topMargin),
            grid.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -topMargin),
            grid.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: sideMargin),
            grid.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -sideMargin),
            v.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
        ])
        view = v
        build()
        if grid.numberOfColumns > 0 {
            grid.column(at: 0).xPlacement = .trailing
            grid.rowAlignment = .firstBaseline
        }
        // Each page's height fits its content: toolbar-style tabs resize the window to it when switching
        v.layoutSubtreeIfNeeded()
        preferredContentSize = v.fittingSize
    }

    func build() {}

    /// One row: right-aligned label + control
    func row(_ label: String, _ control: NSView) {
        grid.addRow(with: [NSTextField(labelWithString: label.isEmpty ? "" : label + ":"), control])
    }

    /// Small grey explanatory text below a control
    func note(_ text: String) {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        l.textColor = .secondaryLabelColor
        l.preferredMaxLayoutWidth = 340
        grid.addRow(with: [NSGridCell.emptyContentView, l])
    }

    /// Subtitle style (SubtitleStyle.swift): size, colour, look, position; changes apply at once
    func subtitleStyleRows() {
        let st = SubtitleStyle.current
        let d = UserDefaults.standard
        row(String(localized: "字幕大小"), SliderRow(range: SubtitleStyle.scaleRange,
                                                    get: { SubtitleStyle.current.scale }, text: { SubtitleStyle.current.scaleText },
                                                    set: SubtitleStyle.setScale, reset: { SubtitleStyle.setScale(1) }))
        row(String(localized: "字幕颜色"), popup(SubtitleStyle.colors.map { ($0.title, $0.id) }, current: st.color) { v in
            d.set(v ?? "white", forKey: SubtitleStyle.colorKey)
        })
        row(String(localized: "字幕效果"), popup(SubtitleStyle.Look.allCases.map { (SubtitleStyle.lookTitle($0), $0.rawValue) },
                                              current: st.look.rawValue) { v in
            d.set(v ?? "shadow", forKey: SubtitleStyle.lookKey)
        })
        row(String(localized: "字幕位置"), SliderRow(range: SubtitleStyle.raiseRange,
                                                    get: { SubtitleStyle.current.raise }, text: { SubtitleStyle.current.raiseText },
                                                    set: SubtitleStyle.setRaise, reset: { SubtitleStyle.setRaise(SubtitleStyle.defaultRaise) }))
    }

    /// Second subtitle style: size, colour, look and placement (above the main subtitle or at the top)
    func secondSubtitleStyleRows() {
        let st = SubtitleStyle.second
        let d = UserDefaults.standard
        row(String(localized: "字幕大小"), SliderRow(range: SubtitleStyle.scaleRange,
                                                    get: { SubtitleStyle.second.scale }, text: { SubtitleStyle.second.scaleText },
                                                    set: SubtitleStyle.setScale2, reset: { SubtitleStyle.setScale2(SubtitleStyle.defaultScale2) }))
        row(String(localized: "字幕颜色"), popup(SubtitleStyle.colors.map { ($0.title, $0.id) }, current: st.color) { v in
            d.set(v ?? SubtitleStyle.defaultColor2, forKey: SubtitleStyle.color2Key)
        })
        row(String(localized: "字幕效果"), popup(SubtitleStyle.Look.allCases.map { (SubtitleStyle.lookTitle($0), $0.rawValue) },
                                              current: st.look.rawValue) { v in
            d.set(v ?? "shadow", forKey: SubtitleStyle.look2Key)
        })
        row(String(localized: "字幕位置"), popup(SubtitleStyle.SecondPlacement.allCases.map { (SubtitleStyle.placementTitle($0), $0.rawValue) },
                                              current: SubtitleStyle.secondPlacement.rawValue) { v in
            d.set(v ?? "above", forKey: SubtitleStyle.placement2Key)
        })
    }

    /// Hardware decoding: off sends every video to FFmpeg; the playing video reopens at the current position
    func hardwareDecodeCheckbox() -> NSButton {
        checkbox(String(localized: "使用硬件解码"), "hardwareDecode") {
            hardwareDecodeEnabled = Prefs.hardwareDecode
            PlayerTarget.shared.player?.reopenCurrent()
        }
    }

    /// HDR output (macOS 26 and later): off, the system tone-maps HDR video to SDR
    func hdrCheckbox() -> NSButton {
        checkbox(String(localized: "以 HDR 显示 HDR 视频"), "hdrOutput") { PlayerTarget.shared.player?.playerView.applyDynamicRange() }
    }

    /// Audio output device: follow the system, or a chosen device
    func outputDevicePopup() -> NSPopUpButton {
        let cur = UserDefaults.standard.string(forKey: PlayerExtras.deviceKey)
        var devices: [(String, String?)] = [(String(localized: "跟随系统设置"), "")]
        devices += PlayerExtras.outputDevices().map { ($0.name, $0.uid) }
        if let cur, !devices.contains(where: { $0.1 == cur }) {
            devices.append((String(localized: "之前选的设备 (未连接)"), cur))
        }
        return popup(devices, current: cur ?? "", separatorsAfter: [0]) { v in
            UserDefaults.standard.set((v ?? "").isEmpty ? nil : v, forKey: PlayerExtras.deviceKey)
            PlayerTarget.shared.player?.extras.applyAudioDevice()
        }
    }

    func spacer() {
        let r = grid.addRow(with: [NSGridCell.emptyContentView, NSGridCell.emptyContentView])
        r.height = 4
    }

    func checkbox(_ title: String, _ key: String, _ changed: (() -> Void)? = nil) -> NSButton {
        let b = ActionButton(checkboxWithTitle: title, target: nil, action: nil)
        b.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
        b.handler = { b in
            UserDefaults.standard.set(b.state == .on, forKey: key)
            changed?()
        }
        return b
    }

    /// Pop-up menu: options (display name, stored value)
    func popup<T: Equatable>(_ items: [(String, T?)], current: T?, separatorsAfter: Set<Int> = [],
                             _ changed: @escaping (T?) -> Void) -> NSPopUpButton {
        let p = ActionPopUp(frame: .zero, pullsDown: false)
        for (k, it) in items.enumerated() {
            p.addItem(withTitle: it.0)
            p.lastItem?.representedObject = it.1.map { Box($0) }
            if it.1 == current { p.select(p.lastItem) }
            if separatorsAfter.contains(k) { p.menu?.addItem(.separator()) }
        }
        p.handler = { p in changed((p.selectedItem?.representedObject as? Box<T>)?.value) }
        return p
    }
}

final class Box<T> { let value: T; init(_ v: T) { value = v } }

final class ActionButton: NSButton {
    var handler: ((NSButton) -> Void)? { didSet { target = self; action = #selector(fire) } }
    @objc private func fire() { handler?(self) }
}

/// Slider + value + Reset, kept in sync with UserDefaults (the same value is also changed from the keyboard while playing)
final class SliderRow: NSStackView {
    private let slider = NSSlider()
    private let value = NSTextField(labelWithString: "")
    private let get: () -> Double, text: () -> String, set: (Double) -> Void, reset: () -> Void
    private var observer: NSObjectProtocol?

    init(range: ClosedRange<Double>, get: @escaping () -> Double, text: @escaping () -> String,
         set: @escaping (Double) -> Void, reset: @escaping () -> Void) {
        self.get = get; self.text = text; self.set = set; self.reset = reset
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.numberOfTickMarks = 0
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(slid)
        slider.widthAnchor.constraint(equalToConstant: 170).isActive = true
        value.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        value.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        let r = NSButton(title: String(localized: "恢复"), target: self, action: #selector(resetTapped))
        r.controlSize = .small
        r.bezelStyle = .rounded
        addArrangedSubview(slider); addArrangedSubview(value); addArrangedSubview(r)
        refresh()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func refresh() {
        if abs(slider.doubleValue - get()) > 0.0001 { slider.doubleValue = get() }
        value.stringValue = text()
    }
    @objc private func slid() { set(slider.doubleValue) }
    @objc private func resetTapped() { reset() }
}

final class ActionPopUp: NSPopUpButton {
    var handler: ((NSPopUpButton) -> Void)? { didSet { target = self; action = #selector(fire) } }
    @objc private func fire() { handler?(self) }
}

private var player: PlayerWindowController? { PlayerTarget.shared.player }

// MARK: Playback

private final class PlaybackSettings: SettingsPage {
    override func build() {
        row(String(localized: "打开文件时"), checkbox(String(localized: "从上次停下的位置继续播放"), "resumePlayback"))
        row("", checkbox(String(localized: "播完自动播放下一个"), "autoPlayNext"))
        note(String(localized: "下一个: 同一文件夹里的下一个文件, 或片库里的下一集。"))
        spacer()
        row(String(localized: "片头 / 片尾"), popup([
            (String(localized: "显示跳过按钮"), "button"),
            (String(localized: "自动跳过"), "auto"),
            (String(localized: "关闭"), "off"),
        ], current: Prefs.skipSegmentsMode.rawValue) { v in
            UserDefaults.standard.set(v ?? "button", forKey: "skipSegmentsMode")
            player?.refreshSkipSegmentsUI()
        })
        row("", checkbox(String(localized: "从在线数据库查询 (TheIntroDB)"), "skipSegmentsOnline"))
        note(String(localized: "优先使用 Jellyfin / Emby 服务端标记和视频内嵌章节；缺失时按 TMDB 编号从 TheIntroDB 联网查询。"))
        spacer()
        let steps: [(String, Double?)] = [5, 10, 15, 30].map { (String(localized: "\(Int($0)) 秒"), Double($0)) }
        row(String(localized: "快进 / 快退"), popup(steps, current: Prefs.skipSeconds) { v in
            UserDefaults.standard.set(v ?? 10, forKey: "skipSeconds")
        })
        note(String(localized: "方向键、控制栏按钮和键盘媒体键都用这个间隔, ⇧ + 方向键为 1 分钟。"))
        spacer()
        row(String(localized: "窗口"), checkbox(String(localized: "播放窗口总在最前面"), PlayerExtras.floatKey) {
            player?.extras.applyFloat()
        })
        spacer()
        row(String(localized: "解码"), hardwareDecodeCheckbox())
        note(String(localized: "关闭后所有视频都由 FFmpeg 软件解码, 更耗电, 一般只用来排查问题。正在播放的视频会在当前位置重新打开。"))
        if #available(macOS 26.0, *) {   // the system offers this per layer from macOS 26 on
            row("HDR", hdrCheckbox())
            note(String(localized: "关闭后 HDR 视频由系统转为 SDR 显示。立即生效。"))
        }
        spacer()
        row(String(localized: "隔行视频"), checkbox(String(localized: "去隔行"), "deinterlace") { deinterlaceEnabled = Prefs.deinterlace })
        note(String(localized: "DVD、电视录像等隔行扫描的视频改用软件解码并去隔行 (bwdif, 输出双倍帧率), 消除运动时的梳齿纹。从下一个打开的文件开始生效。"))
        spacer()
        row(String(localized: "截图保存到"), ScreenshotFolderControl())
        row("", checkbox(String(localized: "截图包含字幕"), Screenshot.subtitlesKey))
        row(String(localized: "HDR 视频截图"), popup([(String(localized: "转为 SDR (PNG)"), false), (String(localized: "保留 HDR (HEIC)"), true)],
                                                  current: Screenshot.keepHDR) { v in
            UserDefaults.standard.set(v ?? false, forKey: Screenshot.keepHDRKey)
        })
        note(String(localized: "⇧⌘S 截图存成文件, ⌃⇧⌘S 拷贝到剪贴板。截的是视频原始分辨率的画面, 字幕按这个分辨率重新排版。HEIC 在支持 HDR 的屏幕和 app 里保留高亮; PNG 处处都能打开。"))
        spacer()
        let now = ActionButton(title: String(localized: "立即检查"), target: nil, action: nil)
        now.bezelStyle = .rounded
        now.controlSize = .small
        now.handler = { _ in UpdateChecker.shared.check(manual: true) }
        let updates = NSStackView(views: [checkbox(String(localized: "自动检查更新"), UpdateChecker.autoKey) {
            UpdateChecker.shared.settingChanged()
        }, now])
        updates.spacing = 12
        row(String(localized: "更新"), updates)
        note(String(localized: "每天最多向 GitHub 查询一次是否有新版本，不发送其他任何信息。"))
    }
}

/// Folder picker for screenshots; "Default" means the system screenshot folder (usually the Desktop)
private final class ScreenshotFolderControl: NSStackView, NSPathControlDelegate {
    private let path = NSPathControl()

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 8
        path.pathStyle = .popUp
        path.delegate = self
        path.target = self
        path.action = #selector(changed)
        path.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        let reset = NSButton(title: String(localized: "恢复"), target: self, action: #selector(resetTapped))
        reset.controlSize = .small
        reset.bezelStyle = .rounded
        addArrangedSubview(path); addArrangedSubview(reset)
        path.url = Screenshot.folder
    }
    required init?(coder: NSCoder) { fatalError() }

    func pathControl(_ pathControl: NSPathControl, willDisplay openPanel: NSOpenPanel) {
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.directoryURL = Screenshot.folder
    }

    @objc private func changed() {
        guard let u = path.url else { return }
        UserDefaults.standard.set(u.path, forKey: Screenshot.folderKey)
    }

    @objc private func resetTapped() {
        UserDefaults.standard.removeObject(forKey: Screenshot.folderKey)
        path.url = Screenshot.folder
    }
}

// MARK: Audio & Subtitles

private final class AudioSubtitleSettings: SettingsPage {
    override func build() {
        let langs: [(String, String?)] = TrackLanguage.all.map { ($0.title, $0.id) }

        row(String(localized: "首选音轨"), popup([(String(localized: "文件的默认音轨"), "")] + langs,
                                              current: Prefs.preferredAudioLanguage, separatorsAfter: [0]) { v in
            UserDefaults.standard.set(v ?? "", forKey: "preferredAudioLanguage")
        })
        row(String(localized: "首选字幕"), popup([(String(localized: "文件的默认字幕"), ""), (String(localized: "不显示字幕"), "off")] + langs,
                                              current: Prefs.preferredSubtitleLanguage, separatorsAfter: [1]) { v in
            UserDefaults.standard.set(v ?? "", forKey: "preferredSubtitleLanguage")
        })
        note(String(localized: "找不到这种语言时用文件的默认轨。从下一个打开的文件开始生效; 正在播放的可以在“音频和字幕”菜单里换。"))
        spacer()

        subtitleStyleRows()
        note(String(localized: "播放时也可以用 ⌥= ⌥- 调大小、⌥↑ ⌥↓ 调位置、⌥0 恢复。位置调到负数时字幕放到画面下方的黑边里。ASS 特效字幕只调整大小和位置 (颜色和字体按字幕文件自己的样式); 蓝光 PGS 等图形字幕也会跟着缩放和移动。"))
        spacer()

        let header = NSTextField(labelWithString: String(localized: "第二字幕"))
        header.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        grid.addRow(with: [NSGridCell.emptyContentView, header])
        secondSubtitleStyleRows()
        note(String(localized: "第二字幕在播放时从字幕菜单里选 (⇧S 切换), 按剧集或影片记住选择, 默认关闭。它总是按纯文字显示, 只支持文字字幕。"))
        spacer()

        row(String(localized: "声音输出"), outputDevicePopup())
        note(String(localized: "选的设备没有连接时, 暂时用系统的输出设备。"))
    }
}

// MARK: Library

private final class LibrarySettings: SettingsPage {
    override func build() {
        let b = ActionButton(title: String(localized: "设置 TMDB 令牌…"), target: nil, action: nil)
        b.bezelStyle = .rounded
        b.handler = { _ in NSApp.sendAction(#selector(AppDelegate.editTMDBToken(_:)), to: nil, from: nil) }
        row(String(localized: "影片资料"), b)
        if TMDB.hasBuiltInToken {
            note(String(localized: "片名、海报和简介来自 TMDB, 语言跟随 app 的界面语言。一般不用设置令牌, app 自带了一个。"))
        } else {
            note(String(localized: "片名、海报和简介来自 TMDB, 语言跟随 app 的界面语言。这个版本没有自带令牌: 在 themoviedb.org 免费申请一个填进来就行; 不填的话封面用视频截图。"))
        }
    }
}
