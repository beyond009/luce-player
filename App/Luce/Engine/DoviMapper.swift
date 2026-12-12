// Dolby Vision Profile 5 → HDR10, for still images (screenshots, covers).
//
// A P5 base layer is IPTPQc2, not Y'CbCr: the system only turns it into RGB when it composites the frame,
// so a pixel buffer from the decoder or the renderer shows teal colours. This does the conversion on the CPU
// from the frame's RPU, following the same steps as libplacebo:
//   1. reshape each component with the RPU's piecewise polynomial (luma) or MMR (chroma) curves
//   2. ycc_to_rgb matrix (minus offset) → non-linear LMS (PQ)
//   3. PQ EOTF → linear LMS → inverse rgb_to_lms → linear BT.2020 RGB
//   4. PQ OETF → the same signal an HDR10 frame carries
// Coefficient scaling follows FFmpeg's dovi_rpudec.c.

import CoreVideo
import Foundation
import VideoToolbox

/// The last RPUs seen by the demuxer, by presentation time, so the one for the frame on screen can be found later
final class RPULog {
    private let lock = NSLock()
    private var entries: [(Double, [UInt8])] = []
    private let capacity = 2048

    func add(_ nal: [UInt8], at t: Double) {
        lock.lock(); defer { lock.unlock() }
        entries.append((t, nal))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    func clear() { lock.withLock { entries.removeAll() } }

    /// The RPU of the frame shown at time t: the latest one at or before t (or the earliest one after it)
    func rpu(at t: Double) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        let eps = 0.0005
        let before = entries.filter { $0.0 <= t + eps }.max { $0.0 < $1.0 }
        return (before ?? entries.min { $0.0 < $1.0 })?.1
    }

    /// RPU NAL units (type 62) in a length-prefixed HEVC access unit
    static func rpuNALs(_ p: UnsafePointer<UInt8>, _ size: Int, lengthSize: Int) -> [UInt8]? {
        var o = 0
        while o + lengthSize <= size {
            var n = 0
            for k in 0..<lengthSize { n = (n << 8) | Int(p[o + k]) }
            o += lengthSize
            guard n >= 2, o + n <= size else { return nil }
            if (p[o] >> 1) & 0x3f == 62 { return Array(UnsafeBufferPointer(start: p + o, count: n)) }
            o += n
        }
        return nil
    }
}

struct DoviMapper {
    struct Piece {
        var mmr = false
        var poly: [Float] = []            // c0 + c1 s + c2 s²
        var mmrOrder = 0
        var mmrConstant: Float = 0
        var mmrCoef: [Float] = []         // 7 per order
    }
    struct Curve {
        var pivots: [Float] = []          // normalized, num_pieces + 1
        var pieces: [Piece] = []
    }
    var curves: [Curve] = []
    var yccToRGB = [Float](repeating: 0, count: 9)
    var yccOffset = [Float](repeating: 0, count: 3)
    var lmsToRGB = [Float](repeating: 0, count: 9)

    /// Reads the reshaping and colour data from an RPU NAL unit (type 62, with its 2-byte header)
    init?(rpuNAL: [UInt8]) {
        guard let rpu = rpuNAL.withUnsafeBufferPointer({ dovi_parse_unspec62_nalu($0.baseAddress, $0.count) }) else { return nil }
        defer { dovi_rpu_free(rpu) }
        guard dovi_rpu_get_error(rpu) == nil,
              let hdr = dovi_rpu_get_header(rpu) else { return nil }
        defer { dovi_rpu_free_header(hdr) }
        guard let map = dovi_rpu_get_data_mapping(rpu) else { return nil }
        defer { dovi_rpu_free_data_mapping(map) }
        guard let dm = dovi_rpu_get_vdr_dm_data(rpu) else { return nil }
        defer { dovi_rpu_free_vdr_dm_data(dm) }

        let h = hdr.pointee
        let floatCoefs = h.coefficient_data_type != 0
        let denom = Float(pow(2.0, Double(h.coefficient_log2_denom)))
        func coef(_ i: Int64, _ f: UInt64) -> Float {
            // Fixed point: integer part + fraction / 2^log2_denom; float: the fraction field holds the IEEE bits
            floatCoefs ? Float(bitPattern: UInt32(truncatingIfNeeded: f)) : Float(i) + Float(f) / denom
        }
        let pivotScale = 1 / Float((1 << (Int(h.bl_bit_depth_minus8) + 8)) - 1)

        var m = map.pointee
        let curveList = withUnsafeBytes(of: &m.curves) { Array($0.bindMemory(to: DoviReshapingCurve.self)) }
        for c in curveList {
            var curve = Curve()
            var acc = 0
            for i in 0..<c.pivots.len {
                acc += Int(c.pivots.data[i])
                curve.pivots.append(Float(acc) * pivotScale)
            }
            let n = curve.pivots.count - 1
            for i in 0..<max(n, 0) {
                var piece = Piece()
                if let poly = c.polynomial {
                    let order = Int(poly.pointee.poly_order_minus1.data[i]) + 1
                    let ci = poly.pointee.poly_coef_int.list[i]!.pointee, cf = poly.pointee.poly_coef.list[i]!.pointee
                    piece.poly = (0...order).map { coef(ci.data[$0], cf.data[$0]) }
                } else if let mmr = c.mmr {
                    piece.mmr = true
                    piece.mmrOrder = Int(mmr.pointee.mmr_order_minus1.data[i]) + 1
                    piece.mmrConstant = coef(mmr.pointee.mmr_constant_int.data[i], mmr.pointee.mmr_constant.data[i])
                    let ci = mmr.pointee.mmr_coef_int.list[i]!.pointee, cf = mmr.pointee.mmr_coef.list[i]!.pointee
                    for j in 0..<piece.mmrOrder {
                        let a = ci.list[j]!.pointee, b = cf.list[j]!.pointee
                        for k in 0..<7 { piece.mmrCoef.append(coef(a.data[k], b.data[k])) }
                    }
                } else { return nil }
                curve.pieces.append(piece)
            }
            guard !curve.pieces.isEmpty else { return nil }
            curves.append(curve)
        }
        guard curves.count == 3 else { return nil }

        let d = dm.pointee
        let ycc = [d.ycc_to_rgb_coef0, d.ycc_to_rgb_coef1, d.ycc_to_rgb_coef2, d.ycc_to_rgb_coef3, d.ycc_to_rgb_coef4,
                   d.ycc_to_rgb_coef5, d.ycc_to_rgb_coef6, d.ycc_to_rgb_coef7, d.ycc_to_rgb_coef8]
        yccToRGB = ycc.map { Float($0) / 8192 }
        yccOffset = [d.ycc_to_rgb_offset0, d.ycc_to_rgb_offset1, d.ycc_to_rgb_offset2].map { Float(Double($0) / Double(1 << 28)) }
        let lms = [d.rgb_to_lms_coef0, d.rgb_to_lms_coef1, d.rgb_to_lms_coef2, d.rgb_to_lms_coef3, d.rgb_to_lms_coef4,
                   d.rgb_to_lms_coef5, d.rgb_to_lms_coef6, d.rgb_to_lms_coef7, d.rgb_to_lms_coef8].map { Float($0) / 16384 }
        // The RPU matrix only undoes the encoder's crosstalk; LMS → BT.2020 RGB is the fixed IPT (HPE) transform
        guard let inv = Self.invert(lms), let base = Self.invert(Self.rgb2020ToLMS) else { return nil }
        lmsToRGB = Self.multiply(base, inv)
    }

    // MARK: Per-pixel maths

    private func reshape(_ c: Int, _ s: SIMD3<Float>) -> Float {
        let curve = curves[c]
        let v = min(max(s[c], curve.pivots.first!), curve.pivots.last!)
        var i = 0
        while i < curve.pieces.count - 1 && v >= curve.pivots[i + 1] { i += 1 }
        let p = curve.pieces[i]
        var out: Float
        if !p.mmr {
            out = p.poly[0]
            var x: Float = 1
            for k in 1..<p.poly.count { x *= v; out += p.poly[k] * x }
        } else {
            // Terms: s0 s1 s2, s0s1 s0s2 s1s2, s0s1s2; order 2 and 3 use their squares and cubes
            let t: [Float] = [s.x, s.y, s.z, s.x * s.y, s.x * s.z, s.y * s.z, s.x * s.y * s.z]
            out = p.mmrConstant
            var pw = t
            for o in 0..<p.mmrOrder {
                if o > 0 { for k in 0..<7 { pw[k] *= t[k] } }
                for k in 0..<7 { out += p.mmrCoef[o * 7 + k] * pw[k] }
            }
        }
        return min(max(out, 0), 1)
    }

    /// One pixel: base-layer values normalized to 0…1 → BT.2020 PQ R'G'B'
    func map(_ s: SIMD3<Float>) -> SIMD3<Float> {
        let r = SIMD3<Float>(reshape(0, s), reshape(1, s), reshape(2, s)) - SIMD3(yccOffset[0], yccOffset[1], yccOffset[2])
        let m = yccToRGB, l = lmsToRGB
        let lmsPQ = SIMD3<Float>(m[0] * r.x + m[1] * r.y + m[2] * r.z,
                                 m[3] * r.x + m[4] * r.y + m[5] * r.z,
                                 m[6] * r.x + m[7] * r.y + m[8] * r.z)
        let lin = SIMD3<Float>(Self.pqEOTF(lmsPQ.x), Self.pqEOTF(lmsPQ.y), Self.pqEOTF(lmsPQ.z))
        let rgb = SIMD3<Float>(l[0] * lin.x + l[1] * lin.y + l[2] * lin.z,
                               l[3] * lin.x + l[4] * lin.y + l[5] * lin.z,
                               l[6] * lin.x + l[7] * lin.y + l[8] * lin.z)
        return SIMD3(Self.pqOETF(rgb.x), Self.pqOETF(rgb.y), Self.pqOETF(rgb.z))
    }

    static let m1: Float = 2610 / 16384, m2: Float = 2523 / 4096 * 128
    static let c1: Float = 3424 / 4096, c2: Float = 2413 / 4096 * 32, c3: Float = 2392 / 4096 * 32
    /// PQ signal → linear (1 = 10 000 nits)
    static func pqEOTF(_ e: Float) -> Float {
        let p = powf(min(max(e, 0), 1), 1 / m2)
        return powf(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }
    static func pqOETF(_ y: Float) -> Float {
        let p = powf(min(max(y, 0), 1), m1)
        return powf((c1 + c2 * p) / (1 + c3 * p), m2)
    }

    /// BT.2020 RGB → LMS: Hunt-Pointer-Estevez (D65) × RGB→XYZ with 4 % crosstalk, as in ICtCp.
    /// Checked against the system's own rendering of the same clip as P5 and as 8.1: 4 % matches
    /// (mean difference under 1.3/255), 2 % and 0 % come out visibly pinker.
    static let rgb2020ToLMS: [Float] = {
        let hpe: [Float] = [0.40024, 0.70760, -0.08081, -0.22630, 1.16532, 0.04570, 0, 0, 0.91822]
        let xyz: [Float] = [0.636958, 0.144617, 0.168881, 0.262700, 0.677998, 0.059302, 0, 0.028073, 1.060985]
        let c: Float = 0.04
        let k: [Float] = [1 - 2 * c, c, c, c, 1 - 2 * c, c, c, c, 1 - 2 * c]
        return multiply(k, multiply(hpe, xyz))
    }()

    static func multiply(_ a: [Float], _ b: [Float]) -> [Float] {
        (0..<9).map { i in let r = i / 3, c = i % 3; return a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c] }
    }

    static func invert(_ a: [Float]) -> [Float]? {
        let det = a[0] * (a[4] * a[8] - a[5] * a[7]) - a[1] * (a[3] * a[8] - a[5] * a[6]) + a[2] * (a[3] * a[7] - a[4] * a[6])
        guard abs(det) > 1e-9 else { return nil }
        let i = 1 / det
        return [(a[4] * a[8] - a[5] * a[7]) * i, (a[2] * a[7] - a[1] * a[8]) * i, (a[1] * a[5] - a[2] * a[4]) * i,
                (a[5] * a[6] - a[3] * a[8]) * i, (a[0] * a[8] - a[2] * a[6]) * i, (a[2] * a[3] - a[0] * a[5]) * i,
                (a[3] * a[7] - a[4] * a[6]) * i, (a[1] * a[6] - a[0] * a[7]) * i, (a[0] * a[4] - a[1] * a[3]) * i]
    }

    // MARK: Whole frames

    /// A P5 frame (any 4:2:0 layout the system can convert) → RGBA half-float BT.2020 PQ pixel buffer, tagged as such
    func convert(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        // Bring the frame to plain 16-bit-per-sample biplanar 4:2:0 (decoder output may be a compressed format)
        var yuv: CVPixelBuffer?
        let fmt = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        guard CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &yuv) == kCVReturnSuccess, let yuv else { return nil }
        if CVPixelBufferGetPixelFormatType(src) == fmt {
            guard Self.copy(src, to: yuv) else { return nil }
        } else {
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else { return nil }
            defer { VTPixelTransferSessionInvalidate(session) }
            // Copy the source's colour tags so the transfer does not try to convert colours
            CVBufferPropagateAttachments(src, yuv)
            guard VTPixelTransferSessionTransferImage(session, from: src, to: yuv) == noErr else { return nil }
        }

        var out: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &out) == kCVReturnSuccess,
              let out else { return nil }
        CVPixelBufferLockBaseAddress(yuv, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(yuv, .readOnly); CVPixelBufferUnlockBaseAddress(out, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(yuv, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(yuv, 1),
              let oBase = CVPixelBufferGetBaseAddress(out) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(yuv, 0), cStride = CVPixelBufferGetBytesPerRowOfPlane(yuv, 1)
        let oStride = CVPixelBufferGetBytesPerRow(out)
        let cw = CVPixelBufferGetWidthOfPlane(yuv, 1), ch = CVPixelBufferGetHeightOfPlane(yuv, 1)
        let scale: Float = 1 / (1023 * 64)   // 10 bits in the high end of 16

        // Chroma reshaping (MMR) needs luma at the chroma position: done once per chroma sample, 2×2 luma averaged
        var chroma = [SIMD2<Float>](repeating: .zero, count: cw * ch)
        chroma.withUnsafeMutableBufferPointer { cbuf in
            let cb = cbuf
            DispatchQueue.concurrentPerform(iterations: ch) { cy in
                let crow = (cBase + cy * cStride).assumingMemoryBound(to: UInt16.self)
                let y0 = (yBase + min(2 * cy, h - 1) * yStride).assumingMemoryBound(to: UInt16.self)
                let y1 = (yBase + min(2 * cy + 1, h - 1) * yStride).assumingMemoryBound(to: UInt16.self)
                for cx in 0..<cw {
                    let a = min(2 * cx, w - 1), b = min(2 * cx + 1, w - 1)
                    let luma = (Float(y0[a]) + Float(y0[b]) + Float(y1[a]) + Float(y1[b])) * 0.25 * scale
                    let s = SIMD3<Float>(luma, Float(crow[2 * cx]) * scale, Float(crow[2 * cx + 1]) * scale)
                    cb[cy * cw + cx] = SIMD2(reshape(1, s), reshape(2, s))
                }
            }
        }
        let m = yccToRGB, l = lmsToRGB, off = yccOffset
        chroma.withUnsafeBufferPointer { cbuf in
            let cb = cbuf
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let yrow = (yBase + y * yStride).assumingMemoryBound(to: UInt16.self)
                let orow = (oBase + y * oStride).assumingMemoryBound(to: Float16.self)
                let crow = min(y / 2, ch - 1) * cw
                for x in 0..<w {
                    let c = cb[crow + min(x / 2, cw - 1)]
                    let i = reshape(0, SIMD3(Float(yrow[x]) * scale, 0, 0)) - off[0]
                    let p = c.x - off[1], t = c.y - off[2]
                    let L = DoviMapper.pqEOTF(m[0] * i + m[1] * p + m[2] * t)
                    let M = DoviMapper.pqEOTF(m[3] * i + m[4] * p + m[5] * t)
                    let S = DoviMapper.pqEOTF(m[6] * i + m[7] * p + m[8] * t)
                    orow[4 * x] = Float16(DoviMapper.pqOETF(l[0] * L + l[1] * M + l[2] * S))
                    orow[4 * x + 1] = Float16(DoviMapper.pqOETF(l[3] * L + l[4] * M + l[5] * S))
                    orow[4 * x + 2] = Float16(DoviMapper.pqOETF(l[6] * L + l[7] * M + l[8] * S))
                    orow[4 * x + 3] = 1
                }
            }
        }
        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        return out
    }

    private static func copy(_ a: CVPixelBuffer, to b: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, []) }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(a, plane), let d = CVPixelBufferGetBaseAddressOfPlane(b, plane) else { return false }
            let rows = CVPixelBufferGetHeightOfPlane(a, plane)
            let sb = CVPixelBufferGetBytesPerRowOfPlane(a, plane), db = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for r in 0..<rows { memcpy(d + r * db, s + r * sb, min(sb, db)) }
        }
        return true
    }
}

extension DoviMapper: CustomStringConvertible {
    var description: String {
        var s = ""
        for (i, c) in curves.enumerated() {
            s += "c\(i) pivots=\(c.pivots.map { String(format: "%.4f", $0) })\n"
            for p in c.pieces {
                s += p.mmr ? "  mmr o=\(p.mmrOrder) k=\(p.mmrConstant) \(p.mmrCoef.map { String(format: "%.4f", $0) })\n"
                           : "  poly \(p.poly.map { String(format: "%.5f", $0) })\n"
            }
        }
        return s + "ycc=\(yccToRGB) off=\(yccOffset)\nlms2rgb=\(lmsToRGB)"
    }
}
