// "Recently played" on the start page (no file open): the last few local files opened, with progress; a click resumes

import AppKit

final class RecentList: NSView {
    var onOpen: ((URL) -> Void)?
    private var rows: [RecentRow] = []
    private let header = NSTextField(labelWithString: String(localized: "最近播放"))
    static let maxRows = 5
    static let rowHeight: CGFloat = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = NSColor.white.withAlphaComponent(0.4)
        addSubview(header)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var isEmpty: Bool { rows.isEmpty }

    /// Rereads the recently opened files (missing ones skipped)
    func reload() {
        rows.forEach { $0.removeFromSuperview() }
        let fm = FileManager.default
        let urls = NSDocumentController.shared.recentDocumentURLs
            .filter { $0.isFileURL && fm.fileExists(atPath: $0.path) }
            .prefix(Self.maxRows)
        rows = urls.map { u in
            let r = RecentRow(url: u, progress: ResumeStore.progress(for: u))
            r.onClick = { [weak self] in self?.onOpen?(u) }
            addSubview(r)
            return r
        }
        header.isHidden = rows.isEmpty
        needsLayout = true
    }

    var fittingHeight: CGFloat { rows.isEmpty ? 0 : 22 + CGFloat(rows.count) * Self.rowHeight }

    override func layout() {
        super.layout()
        header.sizeToFit()
        header.frame.origin = CGPoint(x: 10, y: 0)
        for (k, r) in rows.enumerated() {
            r.frame = CGRect(x: 0, y: 22 + CGFloat(k) * Self.rowHeight, width: bounds.width, height: Self.rowHeight - 2)
        }
    }
}

private final class RecentRow: NSView {
    var onClick: (() -> Void)?
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let fraction: Double?
    private var hover = false { didSet { needsDisplay = true } }

    init(url: URL, progress: (position: Double, duration: Double)?) {
        if let p = progress, p.duration > 0 { fraction = min(1, p.position / p.duration) } else { fraction = nil }
        super.init(frame: .zero)
        name.stringValue = url.deletingPathExtension().lastPathComponent
        name.font = .systemFont(ofSize: 13)
        name.textColor = NSColor.white.withAlphaComponent(0.85)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = NSColor.white.withAlphaComponent(0.45)
        detail.alignment = .right
        if let p = progress {
            detail.stringValue = p.duration > 0 ? "\(formatTime(p.position)) / \(formatTime(p.duration))" : formatTime(p.position)
        }
        addSubview(name)
        addSubview(detail)
        toolTip = url.path
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        detail.sizeToFit()
        let dw = detail.stringValue.isEmpty ? 0 : detail.frame.width
        let h = name.intrinsicContentSize.height
        let y = ((bounds.height - h) / 2 - 1).rounded()
        detail.frame = CGRect(x: bounds.width - 10 - dw, y: y + 1, width: dw, height: h)
        name.frame = CGRect(x: 10, y: y, width: max(0, bounds.width - 30 - dw), height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        if hover {
            NSColor.white.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        // Thin progress bar at the bottom
        if let f = fraction {
            let track = CGRect(x: 10, y: 2, width: bounds.width - 20, height: 2)
            NSColor.white.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1, yRadius: 1).fill()
            Palette.apricot.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: track.width * f, height: 2), xRadius: 1, yRadius: 1).fill()
        }
    }

    override func mouseEntered(with event: NSEvent) { hover = true; NSCursor.pointingHand.set() }
    override func mouseExited(with event: NSEvent) { hover = false; NSCursor.arrow.set() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func mouseDown(with event: NSEvent) {}
}
