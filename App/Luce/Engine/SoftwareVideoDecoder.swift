// Software decoding fallback: formats the system cannot decode in hardware (AV1 on M1/M2, VP9, MPEG-2, VC-1, H.264 10-bit...)
// are decoded by FFmpeg (AV1 preferably with libdav1d) and converted to the system's picture formats (8-bit NV12 / 10-bit P010),
// with colour and static HDR metadata attached, wrapped as CMSampleBuffer for the same AVSampleBufferDisplayLayer.
// So HDR tone mapping is still done by the system and the picture matches the hardware path.
// Limitation: HDR10+ dynamic metadata does not apply on this path (shown with HDR10 static metadata only); Dolby Vision
// Profile 5 is converted to HDR10 per frame on the GPU (DoviGPU.swift), other profiles play their HDR10 base layer.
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
    private let attachments: [String: Any]   // Colour / HDR information, attached to each frame
    private let frameDuration: CMTime
    /// bwdif, for interlaced video (see Deinterlacer.swift)
    private let deinterlacer: Deinterlacer?
    var deinterlacing: Bool { deinterlacer != nil }
    /// Dolby Vision P5: converts each frame with its RPU; nil when the GPU kernel could not be built
    private let dovi: DoviGPU?
    private var doviFailures = 0
    var convertsDolbyVision: Bool { dovi != nil }

    /// The colour tags plus the CGColorSpace they describe. The display layer colour-manages a decoded frame by this
    /// colour space (CoreVideo copies it to the IOSurface as IOSurfaceColorSpace), not by the three tags alone; frames from
    /// VideoToolbox carry it, and without it the software path showed colours a few levels off the hardware path
    static func withColorSpace(_ attachments: [String: Any]) -> [String: Any] {
        var a = attachments
        if let cs = CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?.takeRetainedValue() {
            a[kCVImageBufferCGColorSpaceKey as String] = cs
        }
        return a
    }

    init?(stream: UnsafeMutablePointer<AVStream>, attachments: [String: Any], deinterlace: Bool = false, doviP5: Bool = false) {
        dovi = doviP5 ? DoviGPU() : nil
        let par = stream.pointee.codecpar!
        timeBase = stream.pointee.time_base
        self.attachments = Self.withColorSpace(attachments)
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
        c.pointee.thread_count = 0   // Automatic, by core count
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

    /// Feeds a packet (nil means end of file: flush the held frames) and returns the decoded pictures. Frames before skipUntil are dropped.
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

        // Picture buffer pool (IOSurface, can go straight to system compositing)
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
              var pb = pbOut else { return nil }

        // Format conversion: planar YUV -> semi-planar (NV12 / P010), no scaling
        sws = sws_getCachedContext(sws, Int32(w), Int32(h), srcFmt, Int32(w), Int32(h), dstFmt,
                                   Int32(SWS_POINT.rawValue), nil, nil, nil)
        guard let sws else { return nil }
        // The range stays as it is: output buffers are tagged with the source range (Full / Video), so the conversion must not change it.
        // Otherwise swscale squeezes yuvj420p (MJPEG etc., full range) into limited range, which is then shown as full range and looks grey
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

        if let dovi {
            // The decoder hands each frame's RPU over as side data, without the 2-byte NAL header that libdovi expects
            var rpu: [UInt8]?
            if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER), sd.pointee.size > 0 {
                rpu = [0x7c, 0x01] + UnsafeBufferPointer(start: sd.pointee.data, count: Int(sd.pointee.size))
            }
            if let converted = dovi.convert(pb, rpuNAL: rpu) {
                pb = converted
            } else {
                doviFailures += 1
                if doviFailures == 1 || doviFailures % 500 == 0 { print("[dovi-gpu] frame not converted (\(doviFailures))") }
                CVBufferSetAttachments(pb, attachments as CFDictionary, .shouldPropagate)
            }
        } else {
            CVBufferSetAttachments(pb, attachments as CFDictionary, .shouldPropagate)
        }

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
