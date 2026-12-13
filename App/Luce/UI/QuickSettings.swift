// Quick settings while playing (C, or the sliders button on the control bar): a popover with Video, Audio and
// Subtitles pages. It holds the settings people change in the middle of a film; everything else stays in Settings (⌘,).
// Pages are built fresh each time they are shown, so they reflect the current file (tracks, delays, speed).

import AppKit

@MainActor
final class QuickSettings: NSObject, NSPopoverDelegate {
    private weak var owner: PlayerWindowController?
    private let popover = NSPopover()
    static let tabKey = "quickSettingsTab"

    init(_ owner: PlayerWindowController) {
        self.owner = owner
        super.init()
        popover.behavior = .transient   // closes on a click outside or Esc
        popover.animates = true
        popover.delegate = self
    }

    func toggle() {
        guard let o = owner else { return }
        if popover.isShown { popover.performClose(nil); return }
        o.playerView.holdControls = true
        o.playerView.showControls()   // the anchor button must be on screen
        popover.contentViewController = QuickSettingsContent(owner: o) { [weak self] size in
            self?.popover.contentSize = size
        }
        let anchor = o.playerView.quickSettingsAnchor
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        owner?.playerView.holdControls = false
        owner?.playerView.showControls()   // hide again on the usual timer
        popover.contentViewController = nil
    }
}

/// Segmented control (Video / Audio / Subtitles) over the selected page
@MainActor
private final class QuickSettingsContent: NSViewController {
    private weak var owner: PlayerWindowController?
    private let resized: (NSSize) -> Void
    private let tabs = NSSegmentedControl(labels: [String(localized: "视频"), String(localized: "音频"), String(localized: "字幕")],
                                          trackingMode: .selectOne, target: nil, action: nil)
    private let container = NSView()
    private var page: NSViewController?

    init(owner: PlayerWindowController, resized: @escaping (NSSize) -> Void) {
        self.owner = owner
        self.resized = resized
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView()
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = min(max(UserDefaults.standard.integer(forKey: QuickSettings.tabKey), 0), 2)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(tabs)
        v.addSubview(container)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: v.topAnchor, constant: 12),
            tabs.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            container.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 4),
            container.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        view = v
        showPage()
    }

    @objc private func tabChanged() {
        UserDefaults.standard.set(tabs.selectedSegment, forKey: QuickSettings.tabKey)
        showPage()
    }

    private func showPage() {
        guard let o = owner else { return }
        page?.view.removeFromSuperview()
        page?.removeFromParent()
        let p: SettingsPage
        switch tabs.selectedSegment {
        case 1: p = QuickAudioPage(o)
        case 2: p = QuickSubtitlePage(o)
        default: p = QuickVideoPage(o)
        }
        p.topMargin = 14; p.sideMargin = 20; p.minWidth = 0
        (p as? QuickPage)?.rebuild = { [weak self] in self?.showPage() }
        addChild(p)
        p.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(p.view)
        NSLayoutConstraint.activate([
            p.view.topAnchor.constraint(equalTo: container.topAnchor),
            p.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            p.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            p.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        page = p
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        preferredContentSize = size
        resized(size)
    }
}

// MARK: Pages

@MainActor
private class QuickPage: SettingsPage {
    weak var owner: PlayerWindowController?
    /// Builds the page again in place (set by the panel)
    var rebuild: (() -> Void)?
    init(_ owner: PlayerWindowController) {
        self.owner = owner
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A track menu from the player (its items carry their own actions) shown as a pop-up button
    func trackPopup(_ menu: NSMenu) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.menu = menu
        if let on = menu.items.first(where: { $0.state == .on }) { p.select(on) }
        // Long track names would widen the whole panel; the button truncates its title, the menu still shows it in full
        p.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
        (p.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
        return p
    }
}

private final class QuickVideoPage: QuickPage {
    override func build() {
        guard let o = owner else { return }
        row(String(localized: "画面比例"), popup(AspectMode.allCases.map { ($0.title, $0.rawValue) },
                                              current: o.playerView.aspectMode.rawValue, separatorsAfter: [AspectMode.allCases.count - 2]) { [weak o] v in
            if let v, let m = AspectMode(rawValue: v) { o?.extras.setAspect(m) }
        })
        row(String(localized: "速度"), popup(PlayerWindowController.speeds.map {
            ($0 == 1 ? String(localized: "正常 (1×)") : PlayerWindowController.speedLabel($0), $0)
        }, current: o.speed) { [weak o] v in if let v { o?.setSpeed(v) } })
        spacer()
        row(String(localized: "解码"), hardwareDecodeCheckbox())
        if #available(macOS 26.0, *) { row("HDR", hdrCheckbox()) }
    }
}

private final class QuickAudioPage: QuickPage {
    override func build() {
        guard let o = owner else { return }
        row(String(localized: "音轨"), trackPopup(o.makeAudioMenu()))
        row(String(localized: "音频延迟"), DelayRow(step: 0.05, digits: 2,
                                                   get: { [weak o] in o?.engine?.audioDelay ?? 0 },
                                                   change: { [weak o] d in o?.changeAudioDelay(d) }))
        row(String(localized: "声音输出"), outputDevicePopup())
    }
}

/// With only one subtitle in the file the page is the plain one. With two or more, a small "Main | Second" switch
/// on top shows two pages of the same shape, so each subtitle's track, delay and style sit together and never mix.
private final class QuickSubtitlePage: QuickPage {
    static let slotKey = "quickSubtitleSlot"   // 0 main, 1 second

    override func build() {
        guard let o = owner else { return }
        // Choosing a track can change this page (style rows for the second subtitle, greyed-out entries): rebuild it
        // (shortly after: an embedded track switch reaches the reading thread first, then the track list shows it)
        o.onSubtitleChoiceChanged = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.rebuild?() }
        }
        guard o.canUseSecondSubtitle else { mainRows(o, withSecondMenu: false); return }
        let slot = UserDefaults.standard.integer(forKey: Self.slotKey) == 1 ? 1 : 0
        let seg = NSSegmentedControl(labels: [String(localized: "主字幕"), String(localized: "第二字幕")],
                                     trackingMode: .selectOne, target: self, action: #selector(slotChanged(_:)))
        seg.controlSize = .small
        seg.selectedSegment = slot
        row("", seg)
        if slot == 0 { mainRows(o, withSecondMenu: false) } else { secondRows(o) }
    }

    private func mainRows(_ o: PlayerWindowController, withSecondMenu: Bool) {
        row(String(localized: "字幕"), trackPopup(o.makeSubtitleMenu(includeSecond: withSecondMenu)))
        row(String(localized: "字幕延迟"), DelayRow(step: 0.1, digits: 1,
                                                   get: { [weak o] in o?.subDelay ?? 0 },
                                                   change: { [weak o] d in o?.changeSubDelay(d) }))
        spacer()
        subtitleStyleRows()
    }

    private func secondRows(_ o: PlayerWindowController) {
        row(String(localized: "字幕"), trackPopup(o.makeSecondSubtitleMenu()))
        guard o.hasSecondSubtitle else {
            note(String(localized: "第二字幕显示在主字幕上方，有自己的延迟、大小和颜色。只支持文字字幕。"))
            return
        }
        row(String(localized: "字幕延迟"), DelayRow(step: 0.1, digits: 1,
                                                   get: { [weak o] in o?.subDelay2 ?? 0 },
                                                   change: { [weak o] d in o?.changeSubDelay2(d) }))
        spacer()
        secondSubtitleStyleRows()
    }

    @objc private func slotChanged(_ seg: NSSegmentedControl) {
        UserDefaults.standard.set(seg.selectedSegment, forKey: Self.slotKey)
        rebuild?()
    }
}

/// − value + Reset, for audio and subtitle delay (positive = later)
@MainActor
private final class DelayRow: NSStackView {
    private let value = NSTextField(labelWithString: "")
    private let step: Double, digits: Int
    private let get: () -> Double, change: (Double) -> Void

    init(step: Double, digits: Int, get: @escaping () -> Double, change: @escaping (Double) -> Void) {
        self.step = step; self.digits = digits; self.get = get; self.change = change
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 6
        let minus = NSButton(title: "−", target: self, action: #selector(down))
        let plus = NSButton(title: "+", target: self, action: #selector(up))
        let reset = NSButton(title: String(localized: "恢复"), target: self, action: #selector(resetTapped))
        for b in [minus, plus, reset] { b.bezelStyle = .rounded; b.controlSize = .small }
        value.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        value.alignment = .center
        value.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        addArrangedSubview(minus); addArrangedSubview(value); addArrangedSubview(plus); addArrangedSubview(reset)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() { value.stringValue = String(format: "%+.\(digits)f s", get()) }
    @objc private func down() { change(-step); refresh() }
    @objc private func up() { change(step); refresh() }
    @objc private func resetTapped() { change(-get()); refresh() }
}
