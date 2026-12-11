// Draws the Luce app icon with CoreGraphics and writes the macOS AppIcon set.
// Usage: swift scripts/make_icon.swift <out-dir>   (writes icon_1024.png and AppIcon.appiconset/)
// Design: dark rounded square (macOS icon grid: 824 pt body on a 1024 canvas), a soft-cornered play triangle
// filled with a warm-to-cool "HDR" gradient, a bright glow around it and a faint luminance ramp behind.
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let cs = CGColorSpace(name: CGColorSpace.displayP3)!

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}

/// Rounded triangle pointing right, centred on c, with "radius" r (circumradius) and corner rounding k
func playPath(center c: CGPoint, radius r: CGFloat, corner k: CGFloat) -> CGPath {
    let pts = (0..<3).map { i -> CGPoint in
        let a = CGFloat(i) * 2 * .pi / 3
        return CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
    }
    let p = CGMutablePath()
    let mid = CGPoint(x: (pts[2].x + pts[0].x) / 2, y: (pts[2].y + pts[0].y) / 2)
    p.move(to: mid)
    for i in 0..<3 {
        p.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % 3], radius: k)
    }
    p.closeSubpath()
    return p
}

func draw(size S: Int) -> CGImage {
    let s = CGFloat(S) / 1024
    let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    ctx.interpolationQuality = .high

    // Body: 824x824 at (100,100), corner ~185 (continuous-looking), drop shadow below
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.45))
    ctx.addPath(bodyPath); ctx.setFillColor(rgb(0.05, 0.05, 0.09)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath); ctx.clip()
    // Background: deep night-blue gradient, slightly lighter at the top
    let bg = CGGradient(colorsSpace: cs, colors: [rgb(0.13, 0.13, 0.24), rgb(0.03, 0.03, 0.07)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Soft halo ring around the play symbol (a hint of extended brightness spilling out)
    let ringC = CGPoint(x: 540, y: 512)
    for (r, a) in [(330.0, 0.10), (390.0, 0.06), (450.0, 0.035)] as [(CGFloat, CGFloat)] {
        ctx.addEllipse(in: CGRect(x: ringC.x - r, y: ringC.y - r, width: 2 * r, height: 2 * r))
        ctx.setStrokeColor(rgb(1, 0.7, 0.6, a)); ctx.setLineWidth(5); ctx.strokePath()
    }
    // Glow behind the triangle
    let center = CGPoint(x: 540, y: 512)
    let glow = CGGradient(colorsSpace: cs, colors: [rgb(1.0, 0.55, 0.25, 0.55), rgb(0.85, 0.2, 0.6, 0.18), rgb(0.3, 0.2, 0.9, 0)] as CFArray,
                          locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 400, options: [])
    ctx.restoreGState()

    // Play triangle with the HDR gradient (gold top -> coral -> magenta -> violet bottom)
    let tri = playPath(center: center, radius: 265, corner: 58)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 60, color: rgb(1.0, 0.45, 0.3, 0.9))
    ctx.addPath(tri); ctx.setFillColor(rgb(1, 0.5, 0.35)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tri); ctx.clip()
    let fill = CGGradient(colorsSpace: cs,
                          colors: [rgb(1.0, 0.93, 0.55), rgb(1.0, 0.55, 0.25), rgb(0.95, 0.22, 0.5), rgb(0.42, 0.28, 1.0)] as CFArray,
                          locations: [0, 0.3, 0.62, 1])!
    ctx.drawLinearGradient(fill, start: CGPoint(x: 330, y: 780), end: CGPoint(x: 560, y: 250), options: [])
    // Glossy highlight on the upper half
    let gloss = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.35), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gloss, start: CGPoint(x: 420, y: 760), end: CGPoint(x: 520, y: 520), options: [])
    ctx.restoreGState()

    // Hairline highlight on the body edge
    ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 184, cornerHeight: 184, transform: nil))
    ctx.setStrokeColor(rgb(1, 1, 1, 0.10)); ctx.setLineWidth(3); ctx.strokePath()
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ path: String) {
    let rep = NSBitmapImageRep(cgImage: img)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let fm = FileManager.default
let set = outDir + "/AppIcon.appiconset"
try? fm.createDirectory(atPath: set, withIntermediateDirectories: true)
writePNG(draw(size: 1024), outDir + "/icon_1024.png")
var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = pt * scale
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        writePNG(draw(size: px), set + "/" + name)
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
let json: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: set + "/Contents.json"))
print("wrote \(set)")
