// Takes a frame from the video as its cover (used when there is no poster).
// One frame comes from the player's own demuxer: on the hardware path the compressed frame is decoded by VideoToolbox; on the software path it is already a picture.
// HDR frames are converted by Core Image using the PQ/HLG colour information and brought down to SDR (tone mapped with CIToneMapHeadroom on macOS 15+), then saved as JPEG.
// Dolby Vision P5: the base layer is IPTPQc2, which the system only turns into RGB on screen (VideoToolbox,
// AVAssetReader and AVAssetImageGenerator all give teal pictures). The decoded frame is converted with its
// RPU by DoviMapper, as for screenshots.

import CoreImage
import CoreMedia
import Foundation
import VideoToolbox

enum Thumbnailer {
    private static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                                     .cacheIntermediates: false])

    /// Takes a frame at t seconds and saves it as JPEG. Returns true on success
    static func write(demuxer d: Demuxer, at t: Double, to url: URL, maxWidth: CGFloat = 640) -> Bool {
        guard let img = image(demuxer: d, at: t, maxWidth: maxWidth) else { return false }
        do {
            try context.writeJPEGRepresentation(of: img, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
            return true
        } catch {
            return false
        }
    }

    /// The keyframe near t as an SDR bitmap (scrub bar preview). rotation: degrees counterclockwise, as StreamInfo.rotation
    static func cgImage(demuxer d: Demuxer, at t: Double, maxWidth: CGFloat, rotation: Int = 0) -> CGImage? {
        guard var img = image(demuxer: d, at: t, maxWidth: maxWidth, headroomCap: 2.5) else { return nil }
        if rotation != 0 {
            img = img.transformed(by: CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        return context.createCGImage(img, from: img.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// The keyframe near t, tone-mapped to SDR and scaled to its display shape, at most maxWidth wide.
    /// headroomCap: treat the source as having at most this much headroom. Tone mapping from the full headroom of PQ
    /// darkens the whole picture; with a cap, diffuse white stays near SDR white and only highlights are compressed
    private static func image(demuxer d: Demuxer, at t: Double, maxWidth: CGFloat, headroomCap: Float? = nil) -> CIImage? {
        var img: CIImage
        var displayW: CGFloat
        do {
            guard let grabbed = frame(demuxer: d, at: t) else { return nil }
            var pb = grabbed.0
            if d.info.dovi?.profile == 5 {
                guard let rpu = d.rpuLog.rpu(at: grabbed.1), let m = DoviMapper(rpuNAL: rpu), let rgb = m.convert(pb) else { return nil }
                pb = rgb
            }
            img = CIImage(cvPixelBuffer: pb)
            if #available(macOS 15.0, *), img.contentHeadroom > 1 {
                img = img.applyingFilter("CIToneMapHeadroom", parameters: ["inputSourceHeadroom": headroomCap.map { min($0, img.contentHeadroom) } ?? img.contentHeadroom,
                                                                             "inputTargetHeadroom": 1.0])
            }
            // Scaled to the display aspect ratio (non-square pixels considered)
            displayW = img.extent.width
            if let par = CVBufferCopyAttachment(pb, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any],
               let hs = par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? Double,
               let vs = par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? Double, hs > 0, vs > 0 {
                displayW = img.extent.width * hs / vs
            }
        }
        let w = img.extent.width
        let scale = min(1, maxWidth / displayW)
        return img.transformed(by: CGAffineTransform(scaleX: scale * displayW / w, y: scale))
    }

    /// Seeks near t seconds and returns the first video packet (a keyframe)
    private static func prepare(_ d: Demuxer, at t: Double) {
        d.selectAudio(-1)
        d.selectSubtitle(-1)
        if t > 0 { d.seek(to: t) }
        d.skipUntil = .invalid   // The keyframe itself is wanted; do not skip it
    }

    /// Seeks to the keyframe near t seconds and decodes the first picture (and its presentation time, to find a P5 frame's RPU)
    static func frame(demuxer d: Demuxer, at t: Double) -> (CVPixelBuffer, Double)? {
        prepare(d, at: t)

        var session: VTDecompressionSession?
        defer { if let session { VTDecompressionSessionInvalidate(session) } }
        if let fd = d.formatDescription {
            // P5 is full-range IPT: ask for the samples as they are, so no range or colour conversion touches them
            let attrs: [String: Any]? = d.info.dovi?.profile == 5
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange] : nil
            VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                         imageBufferAttributes: attrs as CFDictionary?, outputCallback: nil, decompressionSessionOut: &session)
            guard session != nil else { return nil }
        }
        var result: (CVPixelBuffer, Double)?
        for _ in 0..<240 {   // Read at most this many packets
            guard let p = d.readPacket() else { break }
            guard case .video(let sb) = p else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if let ib = CMSampleBufferGetImageBuffer(sb) { return (ib, pts) }   // Picture from the software decoder
            guard let session else { return nil }
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, time, _ in
                if status == noErr, let image, result == nil { result = (image, time.seconds) }
            }
            VTDecompressionSessionFinishDelayedFrames(session)
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            if result != nil { return result }
        }
        return result
    }
}
