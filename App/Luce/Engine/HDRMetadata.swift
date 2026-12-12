// Static HDR metadata (mastering display colour volume, content light level) carried in the video bitstream
// rather than the container: HEVC / H.264 SEI messages, AV1 metadata OBUs.
//
// Many MKV files have it only in the bitstream. The system decoder does not look for it there: given a format
// description without it, VideoToolbox outputs frames without it, and the system tone-maps without knowing the
// mastering peak. (AVFoundation does parse the SEI when it reads an MP4 itself, so QuickTime gets it.)
// Demuxer reads the first video packet at open time and passes what it finds here on in the format description.
//
// Both values use the layout of the ISO BMFF mdcv / clli boxes, which is what CoreMedia expects:
//   mdcv: display primaries x, y as u16 in the order G, B, R (units of 0.00002), white point x, y (u16),
//         max and min luminance as u32 (units of 0.0001 cd/m²), big-endian, 24 bytes
//   clli: MaxCLL, MaxFALL as u16, big-endian, 4 bytes
// HEVC and H.264 SEI payloads 137 and 144 have exactly this layout; AV1 uses other units and is converted.

import Foundation

struct BitstreamHDR: Equatable {
    var mdcv: Data?
    var cll: Data?
    var isEmpty: Bool { mdcv == nil && cll == nil }

    /// Keeps a mastering display record only if it gives a usable peak (some encoders write zeros)
    static func validMDCV(_ d: Data) -> Data? {
        guard d.count == 24 else { return nil }
        let b = [UInt8](d)
        let maxLum = UInt32(b[16]) << 24 | UInt32(b[17]) << 16 | UInt32(b[18]) << 8 | UInt32(b[19])
        return maxLum > 0 ? d : nil
    }

    /// Codec "hevc", "h264" or "av1". lengthSize: NAL length prefix size, 0 for Annex-B start codes (unused for AV1).
    static func find(in p: UnsafePointer<UInt8>, count n: Int, codec: String, lengthSize: Int) -> BitstreamHDR {
        if codec == "av1" { return av1(p, n) }
        let hevc = codec == "hevc"
        guard hevc || codec == "h264" else { return BitstreamHDR() }
        var out = BitstreamHDR()
        let nals: [(Int, Int)]
        if lengthSize == 0 {
            nals = Demuxer.annexBNALs(p, n)
        } else {
            var list: [(Int, Int)] = []
            var i = 0
            while i + lengthSize <= n {
                var len = 0
                for k in 0..<lengthSize { len = len << 8 | Int(p[i + k]) }
                i += lengthSize
                guard len > 0, i + len <= n else { break }
                list.append((i, len))
                i += len
            }
            nals = list
        }
        for (o, l) in nals {
            let headerSize = hevc ? 2 : 1
            guard l > headerSize else { continue }
            let isSEI = hevc ? ((p[o] >> 1) & 0x3f) == 39 : (p[o] & 0x1f) == 6   // HEVC prefix SEI / H.264 SEI
            guard isSEI else { continue }
            sei(rbsp(p + o + headerSize, l - headerSize), into: &out)
            if out.mdcv != nil && out.cll != nil { break }
        }
        return out
    }

    /// NAL payload with emulation-prevention bytes removed (00 00 03 → 00 00)
    static func rbsp(_ p: UnsafePointer<UInt8>, _ n: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var zeros = 0
        for i in 0..<n {
            let b = p[i]
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            zeros = b == 0 ? zeros + 1 : 0
            out.append(b)
        }
        return out
    }

    /// Walks the SEI messages of one SEI NAL (RBSP)
    static func sei(_ b: [UInt8], into out: inout BitstreamHDR) {
        var i = 0
        func varValue() -> Int? {
            var v = 0
            while i < b.count {
                let x = Int(b[i]); i += 1
                v += x
                if x != 0xff { return v }
            }
            return nil
        }
        // Stop at the RBSP trailing bits (0x80) that end the NAL
        while i < b.count && !(i == b.count - 1 && b[i] == 0x80) {
            guard let type = varValue(), let size = varValue(), i + size <= b.count else { return }
            let payload = Data(b[i..<(i + size)])
            if type == 137 && size == 24, out.mdcv == nil { out.mdcv = validMDCV(payload) }
            if type == 144 && size == 4, out.cll == nil { out.cll = payload }
            i += size
        }
    }

    /// AV1 temporal unit: metadata OBUs of type HDR_CLL (1) and HDR_MDCV (2)
    static func av1(_ p: UnsafePointer<UInt8>, _ n: Int) -> BitstreamHDR {
        var out = BitstreamHDR()
        var i = 0
        func leb128(_ limit: Int) -> Int? {
            var v = 0
            for k in 0..<8 {
                guard i < limit else { return nil }
                let x = Int(p[i]); i += 1
                v |= (x & 0x7f) << (7 * k)
                if x & 0x80 == 0 { return v }
            }
            return nil
        }
        while i < n {
            let h = p[i]; i += 1
            let type = (h >> 3) & 0xf
            if (h >> 2) & 1 == 1 { i += 1 }   // extension header
            let size: Int
            if (h >> 1) & 1 == 1 { guard let s = leb128(n) else { break }; size = s } else { size = n - i }
            guard size >= 0, i + size <= n else { break }
            let end = i + size
            if type == 5, let mtype = leb128(end) {   // OBU_METADATA
                let body = Array(UnsafeBufferPointer(start: p + i, count: end - i))
                func u16(_ o: Int) -> Int { Int(body[o]) << 8 | Int(body[o + 1]) }
                func u32(_ o: Int) -> Int { Int(body[o]) << 24 | Int(body[o + 1]) << 16 | Int(body[o + 2]) << 8 | Int(body[o + 3]) }
                if mtype == 1, body.count >= 4, out.cll == nil {
                    out.cll = Data(body[0..<4])
                } else if mtype == 2, body.count >= 24, out.mdcv == nil {
                    // Primaries R, G, B and white point in 0.16 fixed point; max luminance 24.8, min 18.14 (cd/m²)
                    var d = Data()
                    func put16(_ v: Int) { d.append(UInt8((v >> 8) & 0xff)); d.append(UInt8(v & 0xff)) }
                    func put32(_ v: Int) { for s in [24, 16, 8, 0] { d.append(UInt8((v >> s) & 0xff)) } }
                    func xy(_ v: Int) -> Int { Int((Double(v) / 65536 * 50000).rounded()) }
                    for c in [1, 2, 0] { put16(xy(u16(c * 4))); put16(xy(u16(c * 4 + 2))) }   // G, B, R
                    put16(xy(u16(12))); put16(xy(u16(14)))
                    put32(Int((Double(u32(16)) / 256 * 10000).rounded()))
                    put32(Int((Double(u32(20)) / 16384 * 10000).rounded()))
                    out.mdcv = validMDCV(d)
                }
            }
            i = end
            if out.mdcv != nil && out.cll != nil { break }
        }
        return out
    }
}
