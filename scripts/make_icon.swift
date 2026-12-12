// Draws the Luce app icon with CoreGraphics and writes the macOS AppIcon set.
// Usage: swift scripts/make_icon.swift <out-dir>   (writes icon_1024.png and AppIcon.appiconset/)
// Design: dark rounded square (macOS icon grid: 824 pt body on a 1024 canvas), a soft-cornered play triangle
// filled with a warm-to-cool "HDR" gradient, a gentle glow around it and a faint luminance ramp behind.
// Palette (shared with the website and the app UI, see Palette in UI/Theme.swift):
//   apricot oklch(0.83 0.09 68), rose oklch(0.71 0.13 8), violet oklch(0.65 0.12 312); values below are Display P3.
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
    // Background: deep muted violet, slightly lighter at the top
    let bg = CGGradient(colorsSpace: cs, colors: [rgb(0.157, 0.134, 0.211), rgb(0.042, 0.036, 0.079)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Soft halo ring around the play symbol (a hint of extended brightness spilling out)
    let ringC = CGPoint(x: 540, y: 512)
    for (r, a) in [(330.0, 0.06), (390.0, 0.035), (450.0, 0.02)] as [(CGFloat, CGFloat)] {
        ctx.addEllipse(in: CGRect(x: ringC.x - r, y: ringC.y - r, width: 2 * r, height: 2 * r))
        ctx.setStrokeColor(rgb(0.905, 0.748, 0.559, a)); ctx.setLineWidth(5); ctx.strokePath()
    }
    // Glow behind the triangle
    let center = CGPoint(x: 540, y: 512)
    let glow = CGGradient(colorsSpace: cs, colors: [rgb(0.905, 0.748, 0.559, 0.26), rgb(0.844, 0.510, 0.575, 0.09), rgb(0.630, 0.481, 0.750, 0)] as CFArray,
                          locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 400, options: [])
    ctx.restoreGState()

    // Play triangle with the palette gradient (apricot top -> rose -> violet bottom)
    let tri = playPath(center: center, radius: 265, corner: 58)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 44, color: rgb(0.844, 0.510, 0.575, 0.45))
    ctx.addPath(tri); ctx.setFillColor(rgb(0.844, 0.510, 0.575)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tri); ctx.clip()
    let fill = CGGradient(colorsSpace: cs,
                          colors: [rgb(0.95, 0.85, 0.70), rgb(0.905, 0.748, 0.559), rgb(0.844, 0.510, 0.575), rgb(0.630, 0.481, 0.750)] as CFArray,
                          locations: [0, 0.18, 0.5, 0.88])!
    ctx.drawLinearGradient(fill, start: CGPoint(x: 330, y: 780), end: CGPoint(x: 560, y: 250), options: [])
    // Glossy highlight on the upper half
    let gloss = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.22), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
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
