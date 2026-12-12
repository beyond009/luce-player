// Turns scroll-wheel events into player actions: vertical = volume, horizontal = seek.
// Kept apart from the view (no AppKit) so the rules can be tested headless.
//
// - A trackpad gesture (events with phases) keeps the axis it started on.
// - A smooth-scrolling mouse sends pixel deltas without phases: each event stands alone.
// - A notched wheel sends line deltas: one notch is a fixed step.
// The caller passes distances that already follow the fingers (up / right positive) and drops inertia events.

import Foundation

struct ScrollGesture {
    enum Action: Equatable { case volume(Float), seek(Double) }
    enum Phase { case none, began, changed, ended }

    private enum Axis { case undecided, volume, seek }
    private var axis = Axis.undecided
    private var travel = (x: 0.0, y: 0.0)
    private var seekOwed = 0.0                   // seconds scrolled but not yet sent
    private var volumeOwed = 0.0                 // volume scrolled but not yet sent
    private var lastSeek = -Double.infinity

    static let volumePerPoint = 0.004            // 250 pt for the 0…100 % range
    static let secondsPerPoint = 0.1             // 100 pt = 10 s
    static let notchVolume: Float = 0.05
    static let notchSeconds = 5.0
    static let seekInterval = 0.15               // seeks are sent a few times a second at most

    /// up / right: distance in points (precise) or lines (notched wheel). now: any monotonic clock, in seconds
    mutating func handle(up: Double, right: Double, precise: Bool, phase: Phase, now: Double) -> Action? {
        guard precise else {
            if abs(up) >= abs(right) { return up == 0 ? nil : .volume(up > 0 ? Self.notchVolume : -Self.notchVolume) }
            return .seek(right > 0 ? Self.notchSeconds : -Self.notchSeconds)
        }
        if phase == .none {
            if abs(up) >= abs(right) { return volume(up) }
            seekOwed += right * Self.secondsPerPoint
            return seek(force: false, now: now)
        }
        if phase == .began { axis = .undecided; travel = (0, 0); seekOwed = 0; volumeOwed = 0 }
        defer { if phase == .ended { axis = .undecided } }
        if axis == .undecided {
            travel.x += right; travel.y += up
            guard max(abs(travel.x), abs(travel.y)) >= 4 else { return nil }
            axis = abs(travel.y) >= abs(travel.x) ? .volume : .seek
        }
        if axis == .volume { return volume(up) }
        seekOwed += right * Self.secondsPerPoint
        return seek(force: phase == .ended, now: now)
    }

    /// The volume moves in whole percent; the remainder is carried to the next event
    private mutating func volume(_ points: Double) -> Action? {
        volumeOwed += points * Self.volumePerPoint
        // The small nudge keeps a sum such as 0.01 from truncating to 0 through rounding error
        let d = (volumeOwed * 100 + (volumeOwed < 0 ? -1e-6 : 1e-6)).rounded(.towardZero) / 100
        guard d != 0 else { return nil }
        volumeOwed -= d
        return .volume(Float(d))
    }

    /// One seek for the distance scrolled since the last one
    private mutating func seek(force: Bool, now: Double) -> Action? {
        guard abs(seekOwed) >= 1, force || now - lastSeek >= Self.seekInterval else { return nil }
        lastSeek = now
        defer { seekOwed = 0 }
        return .seek(seekOwed)
    }
}
