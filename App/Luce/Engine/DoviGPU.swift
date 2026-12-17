// Dolby Vision Profile 5 → HDR10 on the GPU, for the software decoding path.
//
// The hardware path leaves P5 to the system (dvh1 + dvcC). When the system decoder cannot take the stream, FFmpeg
// decodes it and the base layer comes out as IPTPQc2, which looks teal if shown as Y'CbCr. This does what DoviMapper
// does for stills (same steps, same maths), per frame in a Metal compute kernel, and writes BT.2020 PQ Y'CbCr
// (P010, video range), so the frame goes to the display layer like any HDR10 frame from the software path.
// One thread handles a 2×2 block: chroma is reshaped once at the chroma sample (luma averaged, as DoviMapper does),
// the four pixels are converted, and their R'G'B' averaged gives the output chroma.

import CoreVideo
import Foundation
import Metal

final class DoviGPU {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var lastRPU: [UInt8] = []
    private var params: [Float] = []

    // Parameter buffer layout, shared with the kernel (flat floats keep Swift and Metal layouts trivially in step)
    static let pieceStride = 27     // isMMR, order, poly[3], mmrConstant, mmrCoef[21]
    static let maxPieces = 8
    /// The output's colour: BT.2020 PQ, with its colour space (see SoftwareVideoDecoder.withColorSpace)
    private static let pqTags = SoftwareVideoDecoder.withColorSpace([
        kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_2020,
        kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
        kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_2020,
    ])
    static let curveStride = 10 + maxPieces * pieceStride   // pivots[9], pieceCount, pieces
    static let paramCount = 3 * curveStride + 9 + 3 + 9     // curves, ycc_to_rgb, offsets, lms_to_rgb

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let lib = try device.makeLibrary(source: Self.source, options: nil)
            guard let fn = lib.makeFunction(name: "p5ToHDR10") else { return nil }
            pipeline = try device.makeComputePipelineState(function: fn)
        } catch {
            print("[dovi-gpu] \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    /// Flattens a mapper into the kernel's parameter layout; nil if it has more pieces than the layout holds
    static func pack(_ m: DoviMapper) -> [Float]? {
        var p = [Float](repeating: 0, count: paramCount)
        guard m.curves.count == 3 else { return nil }
        for (c, curve) in m.curves.enumerated() {
            guard curve.pieces.count <= maxPieces, curve.pivots.count == curve.pieces.count + 1 else { return nil }
            let base = c * curveStride
            for (i, v) in curve.pivots.enumerated() { p[base + i] = v }
            p[base + 9] = Float(curve.pieces.count)
            for (i, piece) in curve.pieces.enumerated() {
                let o = base + 10 + i * pieceStride
                if piece.mmr {
                    guard piece.mmrOrder >= 1, piece.mmrOrder <= 3, piece.mmrCoef.count == piece.mmrOrder * 7 else { return nil }
                    p[o] = 1
                    p[o + 1] = Float(piece.mmrOrder)
                    p[o + 5] = piece.mmrConstant
                    for (k, v) in piece.mmrCoef.enumerated() { p[o + 6 + k] = v }
                } else {
                    guard !piece.poly.isEmpty, piece.poly.count <= 3 else { return nil }
                    p[o + 1] = Float(piece.poly.count)
                    for (k, v) in piece.poly.enumerated() { p[o + 2 + k] = v }
                }
            }
        }
        let tail = 3 * curveStride
        for i in 0..<9 { p[tail + i] = m.yccToRGB[i] }
        for i in 0..<3 { p[tail + 9 + i] = m.yccOffset[i] }
        for i in 0..<9 { p[tail + 12 + i] = m.lmsToRGB[i] }
        return p
    }

    /// One decoded P5 frame (P010, full range, IPT) and its RPU (NAL unit with header) → BT.2020 PQ P010 video range.
    /// A missing RPU reuses the last one. nil when nothing can be converted.
    func convert(_ src: CVPixelBuffer, rpuNAL: [UInt8]?) -> CVPixelBuffer? {
        if let rpu = rpuNAL, rpu != lastRPU {
            if let m = DoviMapper(rpuNAL: rpu), let p = Self.pack(m) { params = p; lastRPU = rpu }
        }
        guard !params.isEmpty, CVPixelBufferGetPlaneCount(src) == 2,
              let srcSurface = CVPixelBufferGetIOSurface(src)?.takeUnretainedValue() else { return nil }
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        if pool == nil || poolSize != (w, h) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        var outBuf: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuf) == kCVReturnSuccess,
              let out = outBuf, let outSurface = CVPixelBufferGetIOSurface(out)?.takeUnretainedValue() else { return nil }

        func texture(_ s: IOSurfaceRef, _ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat, write: Bool) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: CVPixelBufferGetWidthOfPlane(pb, plane),
                                                             height: CVPixelBufferGetHeightOfPlane(pb, plane), mipmapped: false)
            d.usage = write ? .shaderWrite : .shaderRead
            d.storageMode = .shared
            return device.makeTexture(descriptor: d, iosurface: s, plane: plane)
        }
        guard let inY = texture(srcSurface, src, plane: 0, .r16Unorm, write: false),
              let inC = texture(srcSurface, src, plane: 1, .rg16Unorm, write: false),
              let outY = texture(outSurface, out, plane: 0, .r16Unorm, write: true),
              let outC = texture(outSurface, out, plane: 1, .rg16Unorm, write: true),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inY, index: 0); enc.setTexture(inC, index: 1)
        enc.setTexture(outY, index: 2); enc.setTexture(outC, index: 3)
        params.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        enc.dispatchThreads(MTLSize(width: outC.width, height: outC.height, depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }

        CVBufferSetAttachments(out, Self.pqTags as CFDictionary, .shouldPropagate)
        return out
    }

    // Mirrors DoviMapper.reshape / map; see there for the steps
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    constant int PIECE = \(pieceStride);
    constant int CURVE = \(curveStride);

    static float reshape(constant float *p, int c, float3 s) {
        constant float *cv = p + c * CURVE;
        int n = int(cv[9]);
        float v = clamp(s[c], cv[0], cv[n]);
        int i = 0;
        while (i < n - 1 && v >= cv[i + 1]) i++;
        constant float *pc = cv + 10 + i * PIECE;
        float out;
        if (pc[0] == 0) {
            int k = int(pc[1]);
            out = pc[2];
            if (k > 1) out += pc[3] * v;
            if (k > 2) out += pc[4] * v * v;
        } else {
            float t[7] = { s.x, s.y, s.z, s.x * s.y, s.x * s.z, s.y * s.z, s.x * s.y * s.z };
            float pw[7] = { t[0], t[1], t[2], t[3], t[4], t[5], t[6] };
            out = pc[5];
            int order = int(pc[1]);
            for (int o = 0; o < order; o++) {
                if (o > 0) for (int k = 0; k < 7; k++) pw[k] *= t[k];
                for (int k = 0; k < 7; k++) out += pc[6 + o * 7 + k] * pw[k];
            }
        }
        return clamp(out, 0.0f, 1.0f);
    }

    constant float m1 = 2610.0 / 16384.0, m2 = 2523.0 / 4096.0 * 128.0;
    constant float c1 = 3424.0 / 4096.0, c2 = 2413.0 / 4096.0 * 32.0, c3 = 2392.0 / 4096.0 * 32.0;
    static float pqEOTF(float e) {
        float p = powr(clamp(e, 0.0f, 1.0f), 1.0f / m2);
        return powr(max(p - c1, 0.0f) / (c2 - c3 * p), 1.0f / m1);
    }
    static float pqOETF(float y) {
        float p = powr(clamp(y, 0.0f, 1.0f), m1);
        return powr((c1 + c2 * p) / (1.0f + c3 * p), m2);
    }

    // A 10-bit code, rounded, as a 16-bit unorm value with the low 6 bits zero (P010)
    static float code(float v) { return clamp(rint(v), 0.0f, 1023.0f) * 64.0 / 65535.0; }

    kernel void p5ToHDR10(texture2d<float, access::read> inY [[texture(0)]],
                          texture2d<float, access::read> inC [[texture(1)]],
                          texture2d<float, access::write> outY [[texture(2)]],
                          texture2d<float, access::write> outC [[texture(3)]],
                          constant float *p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outC.get_width() || gid.y >= outC.get_height()) return;
        // P010 keeps 10 bits in the high end of 16: unorm value × 65535 / (1023 × 64) = code / 1023
        const float k = 65535.0 / 65472.0;
        uint W = inY.get_width(), H = inY.get_height();
        uint2 q[4] = { gid * 2, gid * 2 + uint2(1, 0), gid * 2 + uint2(0, 1), gid * 2 + uint2(1, 1) };
        float yv[4];
        float lumaSum = 0;
        for (int j = 0; j < 4; j++) {
            q[j] = min(q[j], uint2(W - 1, H - 1));
            yv[j] = inY.read(q[j]).r * k;
            lumaSum += yv[j];
        }
        float2 cs = inC.read(gid).rg * k;
        float3 s = float3(lumaSum * 0.25, cs.x, cs.y);
        constant float *m = p + 3 * CURVE;
        constant float *off = m + 9;
        constant float *l = m + 12;
        float pp = reshape(p, 1, s) - off[1];
        float tt = reshape(p, 2, s) - off[2];
        float3 rgbSum = 0;
        for (int j = 0; j < 4; j++) {
            float ii = reshape(p, 0, float3(yv[j], 0, 0)) - off[0];
            float L = pqEOTF(m[0] * ii + m[1] * pp + m[2] * tt);
            float M = pqEOTF(m[3] * ii + m[4] * pp + m[5] * tt);
            float S = pqEOTF(m[6] * ii + m[7] * pp + m[8] * tt);
            float3 rgb = float3(pqOETF(l[0] * L + l[1] * M + l[2] * S),
                                pqOETF(l[3] * L + l[4] * M + l[5] * S),
                                pqOETF(l[6] * L + l[7] * M + l[8] * S));
            rgbSum += rgb;
            float Y = dot(rgb, float3(0.2627, 0.6780, 0.0593));
            // Video range, 10-bit codes back into the high end of 16 bits
            outY.write(float4(code(64.0 + 876.0 * Y)), q[j]);
        }
        float3 a = rgbSum * 0.25;
        float Ya = dot(a, float3(0.2627, 0.6780, 0.0593));
        float cb = (a.b - Ya) / 1.8814, cr = (a.r - Ya) / 1.4746;
        outC.write(float4(code(512.0 + 896.0 * cb), code(512.0 + 896.0 * cr), 0, 0), gid);
    }
    """
}
