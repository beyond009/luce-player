// Diagnostics: measures the actual on-screen frame cadence (dropped frames / uneven pacing).
// Enabled with LUCE_FRAME_PROBE=1: polls the renderer's displayedPixelBuffer() every millisecond, records when the frame changes,
// and prints an interval histogram every 5 s. Screen capture can't measure this (it redraws the whole window at the display rate); this asks the renderer directly.

import AVFoundation
import QuartzCore
import IOSurface

final class FrameProbe {
    static var enabled: Bool { ProcessInfo.processInfo.environment["LUCE_FRAME_PROBE"] != nil }

    private let renderer: AVSampleBufferVideoRenderer
    private var running = true
    private let lock = NSLock()

    init(renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
        let th = Thread { [weak self] in self?.loop() }
        th.name = "frameprobe"
        th.qualityOfService = .userInteractive
        th.start()
    }

    func stop() { lock.lock(); running = false; lock.unlock() }

    private func loop() {
        guard #available(macOS 14.4, *) else { print("[probe] needs macOS 14.4"); return }
        var last: UInt64 = 0
        var lastChange = 0.0
        var intervals: [Double] = []
        var reportAt = CACurrentMediaTime() + 5
        while true {
            lock.lock(); let go = running; lock.unlock()
            guard go else { return }
            let now = CACurrentMediaTime()
            // Each call returns a new CVPixelBuffer wrapper; compare the backing IOSurface ID instead
            if let pb = renderer.displayedPixelBuffer() {
                let id = Self.fingerprint(pb)
                if id != last {
                    if last != 0, lastChange > 0 { intervals.append((now - lastChange) * 1000) }
                    last = id
                    lastChange = now
                }
            }
            if now >= reportAt {
                report(intervals)
                intervals.removeAll(keepingCapacity: true)
                reportAt = now + 5
            }
            usleep(1000)
        }
    }

    /// ID of the backing IOSurface. The decoder pool rotates surfaces, so consecutive frames never share one; an unchanged ID means the same frame is still shown.
    /// (Pixels are not read: hardware decoder output is often a compressed surface and reading it crashes.)
    private static func fingerprint(_ pb: CVPixelBuffer) -> UInt64 {
        guard let s = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return UInt64(UInt(bitPattern: Unmanaged.passUnretained(pb).toOpaque())) }
        return UInt64(IOSurfaceGetID(s))
    }

    private func report(_ d: [Double]) {
        guard d.count > 2 else { print("[probe] no frame changes (paused?)"); return }
        let sorted = d.sorted()
        let median = sorted[sorted.count / 2]
        let long = d.filter { $0 > median * 1.5 }.count
        var hist: [Int: Int] = [:]
        for x in d { hist[Int((x / 4).rounded()) * 4, default: 0] += 1 }
        let h = hist.sorted { $0.key < $1.key }.map { "\($0.key)ms:\($0.value)" }.joined(separator: " ")
        print(String(format: "[probe] %d frames, median %.1f ms (%.2f fps), %d long gaps (>1.5x), max %.0f ms | %@",
                     d.count + 1, median, 1000 / median, long, sorted.last ?? 0, h))
        fflush(stdout)
    }
}
