// 从视频里截一帧做封面 (没有海报时用)。
// 用播放器同一个解封装器拿到一帧: 硬件路径的压缩帧交给 VideoToolbox 解码, 软件路径直接是画面。
// HDR 画面用 Core Image 按 PQ/HLG 色彩信息转换, 再压到 SDR (macOS 15 起用 CIToneMapHeadroom 色调映射), 存成 JPEG。
// 杜比视界 P5 不截图: 它的基础层不是标准色彩 (IPTPQc2), 要做杜比视界重塑才是正确颜色。
// 系统里只有显示到屏幕时才做这一步; VideoToolbox、AVAssetReader、AVAssetImageGenerator
// 解码出的画面都偏青 (2026-12-11 实测)。以后自己实现重塑 (像 libplacebo 那样) 或用 TMDB 图片代替。

import CoreImage
import CoreMedia
import Foundation
import VideoToolbox

enum Thumbnailer {
    private static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                                     .cacheIntermediates: false])

    /// 在 t 秒处截一帧, 存成 JPEG。成功返回 true
    static func write(demuxer d: Demuxer, at t: Double, to url: URL, maxWidth: CGFloat = 640) -> Bool {
        var img: CIImage
        var displayW: CGFloat
        do {
            guard d.info.dovi?.profile != 5, let pb = frame(demuxer: d, at: t) else { return false }
            img = CIImage(cvPixelBuffer: pb)
            if #available(macOS 15.0, *), img.contentHeadroom > 1 {
                img = img.applyingFilter("CIToneMapHeadroom", parameters: ["inputSourceHeadroom": img.contentHeadroom, "inputTargetHeadroom": 1.0])
            }
            // 按显示比例缩放 (考虑非方形像素)
            displayW = img.extent.width
            if let par = CVBufferCopyAttachment(pb, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any],
               let hs = par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? Double,
               let vs = par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? Double, hs > 0, vs > 0 {
                displayW = img.extent.width * hs / vs
            }
        }
        let w = img.extent.width
        let scale = min(1, maxWidth / displayW)
        img = img.transformed(by: CGAffineTransform(scaleX: scale * displayW / w, y: scale))
        do {
            try context.writeJPEGRepresentation(of: img, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
            return true
        } catch {
            return false
        }
    }

    /// 跳到 t 秒附近, 返回第一个视频包 (关键帧)
    private static func prepare(_ d: Demuxer, at t: Double) {
        d.selectAudio(-1)
        d.selectSubtitle(-1)
        if t > 0 { d.seek(to: t) }
        d.skipUntil = .invalid   // 要关键帧本身, 不要跳过
    }

    /// 跳到 t 秒附近的关键帧, 解码出第一帧画面
    static func frame(demuxer d: Demuxer, at t: Double) -> CVPixelBuffer? {
        prepare(d, at: t)

        var session: VTDecompressionSession?
        defer { if let session { VTDecompressionSessionInvalidate(session) } }
        if let fd = d.formatDescription {
            VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                         imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
            guard session != nil else { return nil }
        }
        var result: CVPixelBuffer?
        for _ in 0..<240 {   // 最多读这么多个包
            guard let p = d.readPacket() else { break }
            guard case .video(let sb) = p else { continue }
            if let ib = CMSampleBufferGetImageBuffer(sb) { return ib }   // 软件解码出的画面
            guard let session else { return nil }
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, let image, result == nil { result = image }
            }
            VTDecompressionSessionFinishDelayedFrames(session)
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            if result != nil { return result }
        }
        return result
    }
}
