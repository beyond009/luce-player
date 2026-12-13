// ASS/SSA styled subtitles: laid out and rendered with libass (fonts, colours, outlines, positioning, \move, \fad, karaoke, rotation…).
// - Embedded subtitles: the track is built from the codec header (extradata, with [Script Info]/[V4+ Styles]), then events are fed one by one;
//   libass drops duplicates by ReadOrder, so events read again after a seek are ignored and the track need not be cleared.
// - External subtitles: the whole file is handed to libass.
// - Fonts: fonts attached to the MKV are registered first; missing fonts are matched to system fonts by CoreText, with fallback for missing glyphs (PingFang for Chinese).
// Output: libass's single-channel alpha bitmaps composited into one premultiplied RGBA image (covering only the area with text), in subtitle-canvas pixels.

import CoreGraphics
import Foundation

final class AssRenderer {
    private let lib: OpaquePointer
    private let renderer: OpaquePointer
    private var track: UnsafeMutablePointer<ASS_Track>?
    private var frameSize = CGSize.zero
    private var storageSize = CGSize.zero
    private var margins = (top: 0, bottom: 0, left: 0, right: 0)
    private var fontScale = 1.0
    private var linePosition = 0.0
    /// Source of the current track (embedded stream index or external file path), to tell whether it must be rebuilt
    private(set) var source: String?

    init?(fonts: [(name: String, data: Data)]) {
        guard let l = ass_library_init() else { return nil }
        lib = l
        ass_set_extract_fonts(l, 1)
        for f in fonts {
            f.data.withUnsafeBytes { b in
                ass_add_font(l, f.name, b.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(b.count))
            }
        }
        guard let r = ass_renderer_init(l) else { ass_library_done(l); return nil }
        renderer = r
        ass_set_fonts(r, nil, "PingFang SC", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
        // Dialogue may use the margins: when the picture is cropped (negative margins), dialogue stays in the visible area
        ass_set_use_margins(r, 1)
        // The font-size factor enlarges dialogue only (as in mpv); positioned effects such as titles and signs stay as they are
        ass_set_selective_style_override_enabled(r, Int32(ASS_OVERRIDE_BIT_SELECTIVE_FONT_SCALE.rawValue))
    }

    deinit {
        if let track { ass_free_track(track) }
        ass_renderer_done(renderer)
        ass_library_done(lib)
    }

    /// Embedded subtitles: an empty track built from the codec header
    func setTrack(header: Data, source: String) {
        if let track { ass_free_track(track) }
        track = ass_new_track(lib)
        if let track, !header.isEmpty {
            var h = header
            h.withUnsafeMutableBytes { b in
                ass_process_codec_private(track, b.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(b.count))
            }
        }
        self.source = source
    }

    /// External subtitles: the whole file (UTF-8)
    func setTrack(file: Data, source: String) {
        if let track { ass_free_track(track) }
        var d = file
        d.append(0)
        track = d.withUnsafeMutableBytes { b in
            ass_read_memory(lib, b.baseAddress?.assumingMemoryBound(to: CChar.self), b.count - 1, nil)
        }
        self.source = source
    }

    func clear() {
        if let track { ass_free_track(track) }
        track = nil
        source = nil
    }

    var eventCount: Int { Int(track?.pointee.n_events ?? 0) }

    /// An embedded subtitle event ("ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text")
    func add(line: String, start: Double, end: Double) {
        guard let track else { return }
        let dur = end.isFinite ? max(0, end - start) : 5
        var bytes = Array(line.utf8)
        bytes.withUnsafeMutableBufferPointer { b in
            b.baseAddress!.withMemoryRebound(to: CChar.self, capacity: b.count) {
                ass_process_chunk(track, $0, Int32(b.count), Int64(start * 1000), Int64(dur * 1000))
            }
        }
    }

    /// Renders the subtitles at `time`. frame: canvas size in pixels (the visible video area on screen); video: the video's own size.
    /// margins: how far the full picture extends beyond the canvas (pixels, negative, as in mpv), e.g. the width cropped off each side by "crop to fill".
    /// libass places positioned subtitles in full-picture coordinates and keeps ordinary dialogue on the canvas. The pixel aspect ratio is derived from the frame and `video`.
    /// nil means unchanged since the last frame (no update needed); (nil, .zero) means no subtitles.
    func render(at time: Double, frame: CGSize, video: CGSize,
                margins m: (top: Int, bottom: Int, left: Int, right: Int) = (0, 0, 0, 0),
                fontScale: Double = 1, linePosition: Double = 0,
                force: Bool) -> (image: CGImage?, rect: CGRect)? {
        guard let track, frame.width >= 1, frame.height >= 1 else { return (nil, .zero) }
        var sizeChanged = false
        if frame != frameSize {
            frameSize = frame
            ass_set_frame_size(renderer, Int32(frame.width), Int32(frame.height))
            sizeChanged = true
        }
        if video != storageSize, video.width > 0 {
            storageSize = video
            ass_set_storage_size(renderer, Int32(video.width), Int32(video.height))
            sizeChanged = true
        }
        if m != margins {
            margins = m
            ass_set_margins(renderer, Int32(m.top), Int32(m.bottom), Int32(m.left), Int32(m.right))
            sizeChanged = true
        }
        // The user's subtitle style: font-size factor (dialogue events only, not titles / effects) and an overall upward shift
        if fontScale != self.fontScale {
            self.fontScale = fontScale
            ass_set_font_scale(renderer, fontScale)
            sizeChanged = true
        }
        if linePosition != self.linePosition {
            self.linePosition = linePosition
            ass_set_line_position(renderer, linePosition)
            sizeChanged = true
        }
        var changed: Int32 = 0
        let head = ass_render_frame(renderer, track, Int64(time * 1000), &changed)
        if changed == 0 && !force && !sizeChanged { return nil }
        lowerTop = Self.lowerTop(head, height: Int(frame.height))
        return Self.composite(head)
    }

    /// Of the last render: top of the bitmaps whose middle lies in the lower half of the frame (nil when none)
    private(set) var lowerTop: CGFloat?

    private static func lowerTop(_ head: UnsafeMutablePointer<ASS_Image>?, height: Int) -> CGFloat? {
        var top = Int.max
        var p = head
        while let img = p?.pointee {
            if img.w > 0, img.h > 0, Int(img.dst_y) + Int(img.h) / 2 > height / 2 { top = min(top, Int(img.dst_y)) }
            p = img.next
        }
        return top == Int.max ? nil : CGFloat(top)
    }

    /// libass bitmap list -> one premultiplied RGBA image (covering only the bounding box of all bitmaps)
    private static func composite(_ head: UnsafeMutablePointer<ASS_Image>?) -> (image: CGImage?, rect: CGRect) {
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var p = head
        while let img = p?.pointee {
            if img.w > 0 && img.h > 0 {
                minX = min(minX, Int(img.dst_x)); minY = min(minY, Int(img.dst_y))
                maxX = max(maxX, Int(img.dst_x + img.w)); maxY = max(maxY, Int(img.dst_y + img.h))
            }
            p = img.next
        }
        guard minX < maxX, minY < maxY else { return (nil, .zero) }
        let w = maxX - minX, h = maxY - minY
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBufferPointer { dst in
            var p = head
            while let img = p?.pointee {
                defer { p = img.next }
                guard img.w > 0, img.h > 0, let bm = img.bitmap else { continue }
                let c = img.color
                let r = (c >> 24) & 0xff, g = (c >> 16) & 0xff, b = (c >> 8) & 0xff
                let a = 255 - (c & 0xff)          // libass alpha is transparency
                if a == 0 { continue }
                let ox = Int(img.dst_x) - minX, oy = Int(img.dst_y) - minY
                let stride = Int(img.stride)
                for y in 0..<Int(img.h) {
                    let row = bm + y * stride
                    var o = ((oy + y) * w + ox) * 4
                    for x in 0..<Int(img.w) {
                        let k = UInt32(row[x])
                        if k != 0 {
                            let sa = k * a / 255
                            let inv = 255 - sa
                            dst[o]     = UInt8((r * sa + UInt32(dst[o]) * inv) / 255)
                            dst[o + 1] = UInt8((g * sa + UInt32(dst[o + 1]) * inv) / 255)
                            dst[o + 2] = UInt8((b * sa + UInt32(dst[o + 2]) * inv) / 255)
                            dst[o + 3] = UInt8(sa + UInt32(dst[o + 3]) * inv / 255)
                        }
                        o += 4
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return (nil, .zero) }
        return (image, CGRect(x: minX, y: minY, width: w, height: h))
    }
}
