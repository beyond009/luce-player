// Measures how bright a window really is on an HDR display.
// Captures one window with ScreenCaptureKit's HDR screenshot preset, so values above SDR white are kept,
// and prints linear green (1.0 = SDR white, about 203 nits for PQ content shown by macOS):
//   line 1: mean of the centre 40 % × 40 %
//   line 2: capture colour space and the brightest value in the window
//   line 3: 19 samples along a horizontal line at one third of the height (left to right)
// A plain screenshot cannot be used for this: it is always tone-mapped to SDR.
//
// Build and run (needs Screen Recording permission for the terminal):
//   swiftc -O scripts/hdrcap.swift -o /tmp/hdrcap
//   /tmp/hdrcap $(scripts/winid Luce)
import AppKit
import CoreGraphics
import ScreenCaptureKit

_ = NSApplication.shared
guard CommandLine.arguments.count == 2, let wid = CGWindowID(CommandLine.arguments[1]) else {
    print("usage: hdrcap <window id>"); exit(2)
}
let sem = DispatchSemaphore(value: 0)
Task {
    defer { sem.signal() }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.windowID == wid }) else { print("no window \(wid)"); exit(1) }
        let cfg = SCStreamConfiguration(preset: .captureHDRScreenshotLocalDisplay)
        cfg.width = Int(w.frame.width); cfg.height = Int(w.frame.height)
        cfg.showsCursor = false
        let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w),
                                                             configuration: cfg)
        // Draw into linear extended-range float RGBA to read the values
        let W = img.width, H = img.height
        var buf = [Float](repeating: 0, count: W * H * 4)
        let ctx = CGContext(data: &buf, width: W, height: H, bitsPerComponent: 32, bytesPerRow: W * 16,
                            space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        let g = { (x: Int, y: Int) in Double(buf[(y * W + x) * 4 + 1]) }
        var sum = 0.0, n = 0
        for y in stride(from: H * 3 / 10, to: H * 7 / 10, by: 3) {
            for x in stride(from: W * 3 / 10, to: W * 7 / 10, by: 3) { sum += g(x, y); n += 1 }
        }
        print(String(format: "centre mean %.3f", sum / Double(max(n, 1))))
        let maxG = stride(from: 1, to: buf.count, by: 4).reduce(Float(0)) { max($0, buf[$1]) }
        print("colorspace:", img.colorSpace?.name as String? ?? "-", String(format: "max G: %.2f", maxG))
        print((1..<20).map { String(format: "%.2f", g(W * $0 / 20, H / 3)) }.joined(separator: " "))
    } catch {
        print("error:", error); exit(1)
    }
}
sem.wait()
