// Preview pictures for the scrub bar: the keyframe nearest the time under the pointer.
// A second demuxer on the same file does the work on its own queue, so playback is not disturbed.
// Only the newest request is served (moving the pointer drops the ones in between); results are cached per time step.
// Local files only: for a network address this would mean a second connection and a seek per picture.

import CoreGraphics
import Foundation

final class ScrubPreview {
    private let url: URL
    private let rotation: Int
    private let step: Double
    private let queue = DispatchQueue(label: "scrub.preview", qos: .userInitiated)
    // Queue only
    private var demuxer: Demuxer?
    private var openFailed = false
    // Main thread only
    private var cache: [Int: CGImage] = [:]
    private var cacheOrder: [Int] = []
    private var pending: (key: Int, done: (CGImage?) -> Void)?
    private var running = false
    private var closed = false

    static let maxWidth: CGFloat = 480   // pixels; shown at up to 240 pt

    init(url: URL, duration: Double, rotation: Int) {
        self.url = url
        self.rotation = rotation
        step = max(1, duration / 300)
    }

    /// Main thread. done is called on the main thread, at once on a cache hit; a request overtaken by a newer one is never answered
    func image(at t: Double, _ done: @escaping (CGImage?) -> Void) {
        guard !closed else { return }
        let key = Int(t / step)
        if let img = cache[key] { pending = nil; done(img); return }
        pending = (key, done)
        runNext()
    }

    private func runNext() {
        guard !running, !closed, let (key, done) = pending else { return }
        pending = nil
        running = true
        let t = Double(key) * step
        queue.async { [self] in
            let img = render(at: t)
            DispatchQueue.main.async { [self] in
                running = false
                guard !closed else { return }
                if let img {
                    cache[key] = img
                    cacheOrder.append(key)
                    if cacheOrder.count > 200 { cache[cacheOrder.removeFirst()] = nil }
                }
                if pending == nil { done(img) }   // a newer request is waiting: skip this picture
                runNext()
            }
        }
    }

    private func render(at t: Double) -> CGImage? {
        if demuxer == nil && !openFailed {
            demuxer = try? Demuxer(url: url)
            openFailed = demuxer == nil
        }
        guard let demuxer else { return nil }
        return Thumbnailer.cgImage(demuxer: demuxer, at: t, maxWidth: Self.maxWidth, rotation: rotation)
    }

    /// Main thread. The demuxer is released on its own queue, after any picture in progress
    func close() {
        closed = true
        pending = nil
        queue.async { self.demuxer = nil }
    }
}
