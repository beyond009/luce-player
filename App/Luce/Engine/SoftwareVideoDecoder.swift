// 软件解码兜底: 系统不能硬件解码的格式 (M1/M2 上的 AV1、VP9、MPEG-2、VC-1、H.264 10-bit...)
// 由 FFmpeg 解码 (AV1 优先用 libdav1d), 转成系统画面格式 (8-bit NV12 / 10-bit P010),
// 附上色彩和 HDR 静态元数据, 包成 CMSampleBuffer 交给同一个 AVSampleBufferDisplayLayer。
// 这样 HDR 色调映射仍然由系统完成, 和硬件解码路径的画面一致。
// 限制: HDR10+ 动态元数据和杜比视界在这条路径上不生效 (只按 HDR10 静态元数据显示)。
// Interlaced video also comes this way, so it can be deinterlaced (Deinterlacer.swift) before display.

import AVFoundation
import CoreMedia
import CoreVideo

final class SoftwareVideoDecoder {
    let decoderName: String
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private let frame: UnsafeMutablePointer<AVFrame>
    private let timeBase: AVRational
    private var sws: UnsafeMutablePointer<SwsContext>?
    private var pool: CVPixelBufferPool?
    private var poolKey = ""
    private var formatDesc: CMVideoFormatDescription?
    private let attachments: [String: Any]   // 色彩 / HDR 信息, 附在每一帧上
    private let frameDuration: CMTime
    /// bwdif, for interlaced video (see Deinterlacer.swift)
    private let deinterlacer: Deinterlacer?
    var deinterlacing: Bool { deinterlacer != nil }

    init?(stream: UnsafeMutablePointer<AVStream>, attachments: [String: Any], deinterlace: Bool = false) {
        let par = stream.pointee.codecpar!
        timeBase = stream.pointee.time_base
        self.attachments = attachments
        frame = av_frame_alloc()
        let fr = stream.pointee.avg_frame_rate
        frameDuration = fr.num > 0 ? CMTime(value: CMTimeValue(fr.den), timescale: fr.num) : .invalid
        deinterlacer = deinterlace ? Deinterlacer(timeBase: timeBase) : nil

        var codec: UnsafePointer<AVCodec>?
        if par.pointee.codec_id == AV_CODEC_ID_AV1 { codec = avcodec_find_decoder_by_name("libdav1d") }
        if codec == nil { codec = avcodec_find_decoder(par.pointee.codec_id) }
        guard let codec, let c = avcodec_alloc_context3(codec) else { return nil }
        ctx = c
        decoderName = String(cString: codec.pointee.name)
        guard avcodec_parameters_to_context(c, par) >= 0 else { return nil }
        c.pointee.pkt_timebase = timeBase
        c.pointee.thread_count = 0   // 自动, 按核心数
        c.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
        guard avcodec_open2(c, codec, nil) >= 0 else { return nil }
    }

    deinit {
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
        avcodec_free_context(&ctx)
        sws_freeContext(sws)
    }

    func flush() {
        avcodec_flush_buffers(ctx)
        deinterlacer?.reset()
    }

    /// 送入一个包 (nil 表示文件结束, 冲出缓存的帧), 返回解码出的画面。早于 skipUntil 的帧直接丢弃。
    func decode(_ pkt: UnsafeMutablePointer<AVPacket>?, skipUntil: CMTime) -> [CMSampleBuffer] {
        var out: [CMSampleBuffer] = []
        guard avcodec_send_packet(ctx, pkt) >= 0 || pkt == nil else { return out }
        func emit(_ f: UnsafeMutablePointer<AVFrame>, _ tb: AVRational) {
            guard f.pointee.pts != AV_NOPTS else { return }
            let pts = CMTime(value: f.pointee.pts * Int64(tb.num), timescale: tb.den)
            if skipUntil.isValid && pts < skipUntil { return }
            // Deinterlaced output has its own frame length (half a frame per field); otherwise the stream's
            let dur = deinterlacer != nil && f.pointee.duration > 0
                ? CMTime(value: f.pointee.duration * Int64(tb.num), timescale: tb.den) : frameDuration
            if let sb = makeSample(f, pts: pts, duration: dur) { out.append(sb) }
        }
        while avcodec_receive_frame(ctx, frame) >= 0 {
            defer { av_frame_unref(frame) }
            frame.pointee.pts = frame.pointee.best_effort_timestamp
            if let d = deinterlacer {
                d.filter(frame) { emit($0, d.outTimeBase) }
            } else {
                emit(frame, timeBase)
            }
        }
        if pkt == nil, let d = deinterlacer { d.filter(nil) { emit($0, d.outTimeBase) } }
        return out
    }

    private func makeSample(_ frame: UnsafeMutablePointer<AVFrame>, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        let w = Int(frame.pointee.width), h = Int(frame.pointee.height)
        let srcFmt = AVPixelFormat(frame.pointee.format)
        guard w > 0, h > 0, let desc = av_pix_fmt_desc_get(srcFmt) else { return nil }
        let highDepth = desc.pointee.comp.0.depth > 8
        let full = frame.pointee.color_range == AVCOL_RANGE_JPEG
        let cvFmt: OSType = highDepth
            ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let dstFmt = highDepth ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12

        // 画面缓冲池 (IOSurface, 可以直接交给系统合成)
        let key = "\(w)x\(h)-\(cvFmt)"
        if pool == nil || key != poolKey {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: cvFmt,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            poolKey = key
            formatDesc = nil
        }
        var pbOut: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return nil }

        // 格式转换: 平面 YUV -> 半平面 (NV12 / P010), 不缩放
        sws = sws_getCachedContext(sws, Int32(w), Int32(h), srcFmt, Int32(w), Int32(h), dstFmt,
                                   Int32(SWS_POINT.rawValue), nil, nil, nil)
        guard let sws else { return nil }
        // 范围保持不变: 输出缓冲按源的范围标 (Full / Video), 转换时就不能改范围。
        // 不设的话 swscale 会把 yuvj420p (MJPEG 等, 全范围) 压成有限范围, 再被当成全范围显示, 画面发灰
        let r: Int32 = full ? 1 : 0
        let coef = sws_getCoefficients(SWS_CS_DEFAULT)
        sws_setColorspaceDetails(sws, coef, r, coef, r, 0, 1 << 16, 1 << 16)
        CVPixelBufferLockBaseAddress(pb, [])
        let dst: [UnsafeMutablePointer<UInt8>?] = [
            CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
            CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self), nil, nil,
        ]
        let dstStride: [Int32] = [Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0)),
                                  Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 1)), 0, 0]
        let d = frame.pointee.data, l = frame.pointee.linesize
        let src: [UnsafePointer<UInt8>?] = [UnsafePointer(d.0), UnsafePointer(d.1), UnsafePointer(d.2), UnsafePointer(d.3)]
        let srcStride: [Int32] = [l.0, l.1, l.2, l.3]
        let rows = sws_scale(sws, src, srcStride, 0, Int32(h), dst, dstStride)
        CVPixelBufferUnlockBaseAddress(pb, [])
        guard rows > 0 else { return nil }

        CVBufferSetAttachments(pb, attachments as CFDictionary, .shouldPropagate)

        if formatDesc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDesc!, imageBuffer: pb) {
            formatDesc = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                         formatDescriptionOut: &formatDesc)
        }
        guard let formatDesc else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                 formatDescription: formatDesc, sampleTiming: &timing, sampleBufferOut: &sb)
        return sb
    }
}
