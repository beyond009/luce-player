// 诊断用: 测量画面实际的显示节奏 (掉帧 / 节奏不均)。
// 环境变量 LUCE_FRAME_PROBE=1 时启用: 每毫秒问一次渲染器 (displayedPixelBuffer)"现在显示的是哪一帧", 换帧时记下时间,
// 每 5 秒打印一次帧间隔分布。录屏测不准 (录屏会按屏幕刷新率重画整个窗口), 这个直接看渲染器。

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
            // 每次拿到的是新的 CVPixelBuffer 包装, 用底层 IOSurface 的编号判断是否换了帧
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

    /// 底层 IOSurface 的编号: 解码器的缓冲池轮流使用多个表面, 相邻两帧不会是同一个; 编号不变说明还在显示同一帧。
    /// (不读像素: 硬解输出常是压缩格式的表面, 直接读会崩溃)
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
