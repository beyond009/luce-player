import AppKit

/// Notices when the main thread stops responding (the window can't be moved or clicked) and keeps a short list for
/// Copy Diagnostics. A background timer posts a heartbeat to the main queue every half second; when the answer comes
/// back more than `threshold` late, the delay is recorded once the main thread is free again.
/// It only measures time: nothing about the stall's cause is collected, and nothing leaves the Mac.
final class HangWatch {
    static let shared = HangWatch()
    static let threshold: Double = 2

    /// Recent stalls, newest last: "12:03:41  3.2 s  (playing)"
    private(set) var recent: [String] = []
    /// What the app was doing, asked on the main thread when a stall ends (e.g. "playing", "library")
    var context: () -> String = { "" }

    private let queue = DispatchQueue(label: "luce.hangwatch", qos: .utility)
    private var timer: DispatchSourceTimer?
    // Touched only on `queue`
    private var sentAt: CFAbsoluteTime = 0, waiting = false, lastTick: CFAbsoluteTime = 0, suspended = false

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 0.5, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        // The timer itself ran late: the Mac slept or the process was stopped (debugger, App Nap). That is not a
        // stall of the main thread, so the pending heartbeat no longer counts
        if lastTick > 0, now - lastTick > 1.5 { suspended = true }
        lastTick = now
        guard !waiting else { return }
        waiting = true
        sentAt = now
        suspended = false
        let sent = now
        DispatchQueue.main.async { [weak self] in
            let delay = CFAbsoluteTimeGetCurrent() - sent
            let doing = delay >= Self.threshold ? (self?.context() ?? "") : ""
            self?.queue.async {
                guard let self else { return }
                let skip = self.suspended
                self.waiting = false
                guard delay >= Self.threshold, !skip else { return }
                DispatchQueue.main.async { self.record(delay, doing) }
            }
        }
    }

    private func record(_ seconds: Double, _ doing: String) {
        let t = Diagnostics.clock.string(from: Date())
        let line = String(format: "%@  %.1f s", t, seconds) + (doing.isEmpty ? "" : "  (\(doing))")
        recent.append(line)
        if recent.count > 10 { recent.removeFirst(recent.count - 10) }
        print("[hang] main thread blocked " + String(format: "%.1f s", seconds) + (doing.isEmpty ? "" : " (\(doing))"))
    }
}
