// Progress bar: thin track + buffered range + played part (the icon's warm gradient) + chapter gaps + thicker with a knob on hover.
// Dragging moves only the knob; the seek happens on release. Hover/drag positions are reported through onHover for the time bubble.

import AppKit

final class ScrubBar: NSView {
    /// Played fraction 0…1
    var played: Double = 0 { didSet { if !dragging && played != oldValue { needsDisplay = true } } }
    /// Fraction buffered (meaningful for network playback)
    var buffered: Double = 0 { didSet { if buffered != oldValue { needsDisplay = true } } }
    /// Chapter starts (fractions)
    var chapters: [Double] = [] { didSet { needsDisplay = true } }
    var isEnabled = true { didSet { needsDisplay = true; if !isEnabled { endHover() } } }
    var onSeek: ((Double) -> Void)?
    /// Position hovered or dragged to (fraction, x in this view); nil = left
    var onHover: ((Double, CGFloat)?) -> Void = { _ in }

    private var hovering = false
    private var dragging = false
    private var dragValue: Double = 0
    private var tracking: NSTrackingArea?

    private static let playedGradient = NSGradient(colors: [Palette.apricot, Palette.rose])!

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private func fraction(_ e: NSEvent) -> Double {
        let x = convert(e.locationInWindow, from: nil).x
        let r = trackRect
        return r.width > 0 ? max(0, min(1, Double((x - r.minX) / r.width))) : 0
    }

    private func report(_ f: Double) {
        let r = trackRect
        onHover((f, r.minX + CGFloat(f) * r.width))
    }

    private func endHover() {
        hovering = false
        needsDisplay = true
        if !dragging { onHover(nil) }
    }

    override func mouseEntered(with e: NSEvent) {
        guard isEnabled else { return }
        hovering = true
        needsDisplay = true
        report(fraction(e))
    }
    override func mouseMoved(with e: NSEvent) {
        guard isEnabled else { return }
        if !hovering { hovering = true; needsDisplay = true }
        report(fraction(e))
    }
    override func mouseExited(with e: NSEvent) { endHover() }

    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        dragging = true
        dragValue = fraction(e)
        report(dragValue)
        needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        guard dragging else { return }
        dragValue = fraction(e)
        report(dragValue)
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        guard dragging else { return }
        dragging = false
        played = dragValue
        needsDisplay = true
        onSeek?(dragValue)
        if !hovering { onHover(nil) }
    }

    /// Track area: knob radius left free on each side
    private var trackRect: CGRect {
        let h: CGFloat = (hovering || dragging) && isEnabled ? 6 : 4
        return CGRect(x: 7, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 14), height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = trackRect
        let radius = r.height / 2
        let track = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor.white.withAlphaComponent(isEnabled ? 0.22 : 0.12).setFill()
        track.fill()
        guard isEnabled else { return }

        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        if buffered > 0 {
            NSColor.white.withAlphaComponent(0.3).setFill()
            CGRect(x: r.minX, y: r.minY, width: r.width * CGFloat(min(1, buffered)), height: r.height).fill()
        }
        let p = dragging ? dragValue : played
        let pw = r.width * CGFloat(max(0, min(1, p)))
        if pw > 0 {
            Self.playedGradient.draw(in: CGRect(x: r.minX, y: r.minY, width: pw, height: r.height), angle: 0)
        }
        // Chapter ticks: 2 pt gaps cut into the track
        NSGraphicsContext.current?.compositingOperation = .clear
        for c in chapters where c > 0.001 && c < 0.999 {
            CGRect(x: (r.minX + r.width * CGFloat(c) - 1).rounded(), y: r.minY, width: 2, height: r.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        if hovering || dragging {
            let d: CGFloat = 13
            let knob = CGRect(x: r.minX + pw - d / 2, y: r.midY - d / 2, width: d, height: d)
            NSGraphicsContext.saveGraphicsState()
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.5)
            sh.shadowBlurRadius = 3
            sh.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: knob).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
