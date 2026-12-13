// Subtitles, decoded by FFmpeg:
// - Text subtitles (SRT / ASS / WebVTT / mov_text...): ASS style tags removed, text only (ASS effects are laid out by libass, see AssRenderer)
// - Bitmap subtitles (PGS / VobSub / DVB): palette bitmaps converted to CGImage and shown at their original position
// Subtitles are drawn in an ordinary layer above the video, at SDR reference white (about 203 nits), so they do not glare on HDR pictures.

import CoreGraphics
import CoreMedia
import Foundation

struct SubEvent {
    var start: Double
    var end: Double             // .infinity means "until the next one" (PGS and other bitmap subtitles)
    var text: String?
    var images: [(CGImage, CGRect)] = []   // Position in subtitle-canvas coordinates (origin top left)
    var canvas: CGSize
    var assLines: [String] = []    // Raw ASS/SSA event line, for libass to lay out
    var stream: Int32 = -1         // The subtitle stream it came from
    /// The canvas is the visible area on screen (ASS rendering); otherwise the full picture (PGS etc. are placed in the film's coordinates and are cropped with the picture in crop modes)
    var canvasIsVisibleArea = false
    /// Place the canvas at its own aspect ratio instead of stretching it to the picture (PGS canvases are 1920×1080 while many encodes crop to 2.40:1)
    var keepCanvasAspect = false
    /// ASS: top (canvas y, origin top left) of the bitmaps in the lower half of the canvas. The image covers every
    /// bitmap, signs at the top included; the second subtitle goes above this instead
    var lowerTop: CGFloat?
}

/// Style markers in text subtitles (private-use characters that never appear in normal text). SubEvent.text carries them; remove them with SubMark.plain before display, or split into runs with SubMark.runs
enum SubMark {
    static let italicOn: Character = "\u{E000}", italicOff: Character = "\u{E001}"
    static let boldOn: Character = "\u{E002}", boldOff: Character = "\u{E003}"
    static let all: Set<Character> = [italicOn, italicOff, boldOn, boldOff]

    static func plain(_ s: String) -> String { String(s.filter { !all.contains($0) }) }

    /// Splits by style: [(text, italic, bold)]
    static func runs(_ s: String) -> [(text: String, italic: Bool, bold: Bool)] {
        var out: [(String, Bool, Bool)] = []
        var cur = "", i = false, b = false
        func flush() { if !cur.isEmpty { out.append((cur, i, b)); cur = "" } }
        for ch in s {
            switch ch {
            case italicOn: flush(); i = true
            case italicOff: flush(); i = false
            case boldOn: flush(); b = true
            case boldOff: flush(); b = false
            default: cur.append(ch)
            }
        }
        flush()
        return out
    }
}

final class SubtitleDecoder {
    let index: Int32
    let codecName: String
    let isBitmap: Bool
    let isASS: Bool
    /// ASS header ([Script Info] / [V4+ Styles])
    let header: Data
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private let timeBase: AVRational
    private let fallbackCanvas: CGSize
    private let keepCanvasAspect: Bool

    init?(stream: UnsafeMutablePointer<AVStream>, index: Int32, videoSize: CGSize) {
        let par = stream.pointee.codecpar!
        self.index = index
        timeBase = stream.pointee.time_base
        codecName = String(cString: avcodec_get_name(par.pointee.codec_id))
        let props = avcodec_descriptor_get(par.pointee.codec_id)?.pointee.props ?? 0
        isBitmap = props & AV_CODEC_PROP_BITMAP_SUB != 0
        isASS = par.pointee.codec_id == AV_CODEC_ID_ASS || par.pointee.codec_id == AV_CODEC_ID_SSA
        header = par.pointee.extradata.map { Data(bytes: $0, count: Int(par.pointee.extradata_size)) } ?? Data()
        guard let codec = avcodec_find_decoder(par.pointee.codec_id), let c = avcodec_alloc_context3(codec) else { return nil }
        ctx = c
        guard avcodec_parameters_to_context(c, par) >= 0 else { return nil }
        c.pointee.pkt_timebase = timeBase
        guard avcodec_open2(c, codec, nil) >= 0 else { return nil }
        fallbackCanvas = videoSize
        keepCanvasAspect = par.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE
    }

    /// Read the canvas size at decode time: PGS carries it in every subtitle, many MKV track headers lack it, and FFmpeg only knows it after the first one
    private var canvas: CGSize {
        let w = Int(ctx?.pointee.width ?? 0), h = Int(ctx?.pointee.height ?? 0)
        return (w > 0 && h > 0) ? CGSize(width: w, height: h) : fallbackCanvas
    }

    deinit { avcodec_free_context(&ctx) }

    func flush() { avcodec_flush_buffers(ctx) }

    func decode(_ pkt: UnsafeMutablePointer<AVPacket>) -> SubEvent? {
        var sub = AVSubtitle()
        var got: Int32 = 0
        guard avcodec_decode_subtitle2(ctx, &sub, &got, pkt) >= 0, got != 0 else { return nil }
        defer { avsubtitle_free(&sub) }

        let base: Double
        if sub.pts != AV_NOPTS {
            base = Double(sub.pts) / Double(AV_TIME_BASE)
        } else if pkt.pointee.pts != AV_NOPTS {
            base = Double(pkt.pointee.pts) * av_q2d(timeBase)
        } else {
            return nil
        }
        var ev = SubEvent(start: base + Double(sub.start_display_time) / 1000,
                          // PGS and other bitmap subtitles use end_display_time = UINT32_MAX for "shown until the next one"
                          end: sub.end_display_time > sub.start_display_time && sub.end_display_time != UInt32.max
                              ? base + Double(sub.end_display_time) / 1000 : .infinity,
                          text: nil, canvas: canvas)
        ev.stream = index
        ev.keepCanvasAspect = keepCanvasAspect
        if ev.end == .infinity && !isBitmap && pkt.pointee.duration > 0 {
            ev.end = base + Double(pkt.pointee.duration) * av_q2d(timeBase)
        }

        var lines: [String] = []
        for k in 0..<Int(sub.num_rects) {
            guard let r = sub.rects[k]?.pointee else { continue }
            switch r.type {
            case SUBTITLE_BITMAP:
                if let img = Self.bitmap(r) {
                    ev.images.append((img, CGRect(x: Int(r.x), y: Int(r.y), width: Int(r.w), height: Int(r.h))))
                }
            case SUBTITLE_ASS:
                if let a = r.ass {
                    let raw = String(cString: a)
                    ev.assLines.append(raw)
                    lines.append(Self.assText(raw))
                }
            case SUBTITLE_TEXT:
                if let t = r.text { lines.append(String(cString: t)) }
            default: break
            }
        }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { ev.text = text }
        return ev   // Events with no content are returned too: bitmap subtitles use them to mean "clear the screen"
    }

    /// ASS event line "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text" -> plain text
    static func assText(_ line: String) -> String {
        var s = Substring(line)
        for _ in 0..<8 {
            guard let c = s.firstIndex(of: ",") else { break }
            s = s[s.index(after: c)...]
        }
        // {...} style tags are removed; the italic / bold ones among them (\\i1 \\i0 \\b1 \\b0 \\bNNN \\r) become SubMark marker characters,
        // shown as italic / bold later (SRT <i> <b>, WebVTT and mov_text all come out of FFmpeg as these tags)
        var out = ""
        var tag = ""
        var inTag = false
        var italic = false, bold = false
        for ch in s {
            if ch == "{" { inTag = true; tag = ""; continue }
            if ch == "}" {
                inTag = false
                var (i, b) = (italic, bold)
                for part in tag.split(separator: "\\").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                    if part == "r" || part.hasPrefix("r") && !part.hasPrefix("rnd") { (i, b) = (false, false) }
                    else if part.hasPrefix("i"), let v = Int(part.dropFirst()) { i = v != 0 }
                    else if part.hasPrefix("b"), !part.hasPrefix("bord"), !part.hasPrefix("be"), !part.hasPrefix("blur"),
                            let v = Int(part.dropFirst()) { b = v == 1 || v >= 600 }
                }
                if i != italic { out.append(i ? SubMark.italicOn : SubMark.italicOff); italic = i }
                if b != bold { out.append(b ? SubMark.boldOn : SubMark.boldOff); bold = b }
                continue
            }
            if inTag { tag.append(ch) } else { out.append(ch) }
        }
        return out.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
    }

    /// Palette bitmap (data[0] indices, data[1] palette of 32-bit ARGB entries) -> CGImage with premultiplied alpha
    static func bitmap(_ r: AVSubtitleRect) -> CGImage? {
        let w = Int(r.w), h = Int(r.h)
        guard w > 0, h > 0, let idx = r.data.0, let palRaw = r.data.1 else { return nil }
        let pal = UnsafeRawPointer(palRaw).assumingMemoryBound(to: UInt32.self)
        let stride = Int(r.linesize.0)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let c = pal[Int(idx[y * stride + x])]
                let a = (c >> 24) & 0xff
                let o = (y * w + x) * 4
                px[o] = UInt8(((c >> 16) & 0xff) * a / 255)
                px[o + 1] = UInt8(((c >> 8) & 0xff) * a / 255)
                px[o + 2] = UInt8((c & 0xff) * a / 255)
                px[o + 3] = UInt8(a)
            }
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
