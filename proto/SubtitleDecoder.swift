// 字幕: FFmpeg 解码, 支持
// - 文本字幕 (SRT / ASS / WebVTT / mov_text...): 去掉 ASS 样式标签, 只保留文字 (原型阶段不做 ASS 特效排版)
// - 图形字幕 (PGS / VobSub / DVB): 调色板位图转成 CGImage, 按原始位置显示
// 字幕画在视频层之上的普通图层里, 亮度是 SDR 参考白 (约 203 nit), 不会在 HDR 画面上刺眼。

import CoreGraphics
import CoreMedia
import Foundation

struct SubEvent {
    var start: Double
    var end: Double             // .infinity 表示"直到下一条" (PGS 等图形字幕)
    var text: String?
    var images: [(CGImage, CGRect)] = []   // 位置是字幕画布坐标 (左上角原点)
    var canvas: CGSize
}

final class SubtitleDecoder {
    let index: Int32
    let codecName: String
    let isBitmap: Bool
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private let timeBase: AVRational
    private let canvas: CGSize

    init?(stream: UnsafeMutablePointer<AVStream>, index: Int32, videoSize: CGSize) {
        let par = stream.pointee.codecpar!
        self.index = index
        timeBase = stream.pointee.time_base
        codecName = String(cString: avcodec_get_name(par.pointee.codec_id))
        let props = avcodec_descriptor_get(par.pointee.codec_id)?.pointee.props ?? 0
        isBitmap = props & AV_CODEC_PROP_BITMAP_SUB != 0
        guard let codec = avcodec_find_decoder(par.pointee.codec_id), let c = avcodec_alloc_context3(codec) else { return nil }
        ctx = c
        guard avcodec_parameters_to_context(c, par) >= 0 else { return nil }
        c.pointee.pkt_timebase = timeBase
        guard avcodec_open2(c, codec, nil) >= 0 else { return nil }
        let w = Int(c.pointee.width), h = Int(c.pointee.height)
        canvas = (w > 0 && h > 0) ? CGSize(width: w, height: h) : videoSize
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
                          end: sub.end_display_time > sub.start_display_time
                              ? base + Double(sub.end_display_time) / 1000 : .infinity,
                          text: nil, canvas: canvas)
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
                if let a = r.ass { lines.append(Self.assText(String(cString: a))) }
            case SUBTITLE_TEXT:
                if let t = r.text { lines.append(String(cString: t)) }
            default: break
            }
        }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { ev.text = text }
        return ev   // 没有内容的事件也返回: 图形字幕用它表示"清屏"
    }

    /// ASS 事件行 "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text" -> 纯文字
    static func assText(_ line: String) -> String {
        var s = Substring(line)
        for _ in 0..<8 {
            guard let c = s.firstIndex(of: ",") else { break }
            s = s[s.index(after: c)...]
        }
        var out = ""
        var inTag = false
        for ch in s {
            if ch == "{" { inTag = true; continue }
            if ch == "}" { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        return out.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
    }

    /// 调色板位图 (data[0] 索引, data[1] 调色板, 每项 32 位 ARGB) -> 预乘 alpha 的 CGImage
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
