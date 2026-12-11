// ASS/SSA 特效字幕: 用 libass 排版和渲染 (字体、颜色、描边、位置、\move、\fad、卡拉 OK、旋转等)。
// - 内嵌字幕: 用 codec 头 (extradata, 含 [Script Info]/[V4+ Styles]) 建轨, 再逐条喂事件;
//   libass 按 ReadOrder 去重, 跳转后补读的重复事件会被忽略, 所以跳转时不用清空。
// - 外挂字幕: 整个文件交给 libass 解析。
// - 字体: MKV 附件里的字体先注册, 找不到的字体由 CoreText 匹配系统字体, 缺字自动回退 (中文用苹方)。
// 输出: 把 libass 的单色 alpha 位图合成成一张预乘 RGBA 图 (只覆盖有字的区域), 坐标是字幕画布的像素坐标。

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
    /// 当前轨道的来源 (内嵌流序号或外挂文件路径), 用来判断是否需要重建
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
        // 对白可以放进边距: 画面被裁切 (负边距) 时对白仍留在可见区域里
        ass_set_use_margins(r, 1)
        // 字号倍数只放大对白 (和 mpv 一样), 标题、招牌等定位特效保持原样
        ass_set_selective_style_override_enabled(r, Int32(ASS_OVERRIDE_BIT_SELECTIVE_FONT_SCALE.rawValue))
    }

    deinit {
        if let track { ass_free_track(track) }
        ass_renderer_done(renderer)
        ass_library_done(lib)
    }

    /// 内嵌字幕: 用 codec 头建一条空轨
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

    /// 外挂字幕: 整个文件 (UTF-8)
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

    /// 内嵌字幕事件 ("ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text")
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

    /// 渲染 time 时刻的字幕。frame: 画布像素尺寸 (屏幕上可见的视频区域); video: 视频原始尺寸。
    /// margins: 完整画面相对画布多出来的部分 (像素, 取负值; 与 mpv 相同), 例如"裁剪填满"时左右被裁掉的宽度。
    /// libass 据此把定位字幕放在完整画面的坐标上, 普通对白留在画布内。像素宽高比由画面区域和 video 自动推算。
    /// 返回 nil 表示和上一帧相同 (不需要更新); 返回 (nil, .zero) 表示没有字幕。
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
        // 用户的字幕样式: 字号倍数 (只作用于对白类事件, 不影响标题 / 特效) 和整体上移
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
        return Self.composite(head)
    }

    /// libass 位图链表 -> 一张预乘 RGBA 图 (只覆盖所有位图的外接矩形)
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
                let a = 255 - (c & 0xff)          // libass 的 alpha 是透明度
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
