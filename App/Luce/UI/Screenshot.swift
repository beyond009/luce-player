// Video screenshots: the displayed frame (from PlaybackEngine.copyDisplayedFrame) written as an image file
// or put on the clipboard. Subtitles and controls are not included.
//
// Colour: CIImage reads the frame's colour attachments. SDR frames are written as sRGB PNG. HDR frames
// (PQ / HLG) are either tone-mapped to SDR (Display P3 PNG, the default) or kept as HDR in a 10-bit
// BT.2100 PQ HEIC, depending on the "screenshotKeepHDR" setting.

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

enum Screenshot {
    static let folderKey = "screenshotFolder"
    static let keepHDRKey = "screenshotKeepHDR"

    /// Where screenshots go: the folder chosen in Settings, else the system screenshot folder, else the Desktop
    static var folder: URL {
        if let p = UserDefaults.standard.string(forKey: folderKey), !p.isEmpty { return URL(fileURLWithPath: p) }
        if let p = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !p.isEmpty {
            let u = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue { return u }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    static var keepHDR: Bool { UserDefaults.standard.bool(forKey: keepHDRKey) }

    static func isHDR(_ pb: CVPixelBuffer) -> Bool {
        guard let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String else { return false }
        return tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            || tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
    }

    /// The frame as it is shown: clean aperture applied, non-square pixels stretched, rotation applied
    static func image(_ pb: CVPixelBuffer, sar: Double, rotation: Int) -> CIImage {
        var img = CIImage(cvPixelBuffer: pb)
        let full = img.extent
        let clean = CVImageBufferGetCleanRect(pb)
        if clean.width > 0, clean.height > 0, clean.width < full.width || clean.height < full.height {
            // CV gives the clean rect from the top left; Core Image counts from the bottom left
            let r = CGRect(x: clean.minX, y: full.height - clean.maxY, width: clean.width, height: clean.height)
            img = img.cropped(to: r)
        }
        if sar != 1 {
            // Stretch rather than squeeze, so no detail is lost
            let t = sar > 1 ? CGAffineTransform(scaleX: sar, y: 1) : CGAffineTransform(scaleX: 1, y: 1 / sar)
            img = img.samplingLinear().transformed(by: t)
        }
        if rotation % 360 != 0 {
            // Same direction as PlayerView's layer transform (both are y-up)
            img = img.transformed(by: CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
        }
        let e = img.extent.integral
        return img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .cropped(to: CGRect(origin: .zero, size: e.size))
    }

    /// SDR version of an HDR image (system tone mapping on macOS 15+, plain clipping before that)
    static func toneMapped(_ img: CIImage) -> CIImage {
        guard #available(macOS 15, *) else { return img }
        let f = CIFilter.toneMapHeadroom()
        f.inputImage = img
        f.targetHeadroom = 1
        return f.outputImage ?? img
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    struct Encoded { let data: Data; let ext: String }

    static func encode(_ img: CIImage, hdr: Bool, keepHDR: Bool) -> Encoded? {
        if hdr && keepHDR, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
           let d = try? context.heif10Representation(of: img, colorSpace: pq, options: [:]) {
            return Encoded(data: d, ext: "heic")
        }
        let space = CGColorSpace(name: hdr ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let sdr = hdr ? toneMapped(img) : img
        return context.pngRepresentation(of: sdr, format: .RGBA8, colorSpace: space).map { Encoded(data: $0, ext: "png") }
    }

    /// "Movie 01.23.45.png" in the folder; a number is added when the name is taken
    static func fileURL(for video: URL?, at seconds: Double, ext: String, in dir: URL) -> URL {
        var stem = video.map { $0.deletingPathExtension().lastPathComponent } ?? "Luce"
        if stem.isEmpty { stem = "Luce" }
        let s = max(0, Int(seconds))
        let stamp = String(format: "%02d.%02d.%02d", s / 3600, s / 60 % 60, s % 60)
        var u = dir.appendingPathComponent("\(stem) \(stamp).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = dir.appendingPathComponent("\(stem) \(stamp) \(n).\(ext)")
            n += 1
        }
        return u
    }

    /// Puts the image on the clipboard: PNG, plus HEIC when HDR is kept (apps that understand HDR take that)
    static func copyToPasteboard(_ img: CIImage, hdr: Bool) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard let png = encode(img, hdr: hdr, keepHDR: false) else { return false }
        let item = NSPasteboardItem()
        if hdr && keepHDR, let heic = encode(img, hdr: true, keepHDR: true), heic.ext == "heic" {
            item.setData(heic.data, forType: NSPasteboard.PasteboardType("public.heic"))
        }
        item.setData(png.data, forType: .png)
        return pb.writeObjects([item])
    }
}

/// "avc1"-style text for a pixel format code (for logs)
func fourCC(_ c: OSType) -> String {
    let b = [24, 16, 8, 0].map { UInt8((c >> $0) & 0xff) }
    return b.allSatisfy { $0 >= 32 && $0 < 127 } ? String(decoding: b, as: UTF8.self) : String(c)
}
