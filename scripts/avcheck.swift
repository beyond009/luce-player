// 用 AVFoundation (QuickTime 使用的系统框架) 检查测试片源:
// 能否播放、是否识别为 HDR、编码标签、DV 配置、能否解码首帧。
//
// 编译: swiftc -O -swift-version 5 scripts/avcheck.swift -o scripts/avcheck
// 用法: scripts/avcheck testsuite/*.mp4 testsuite/*.mkv

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

func fourCC(_ v: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xff) }
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

func check(_ path: String) async -> [String: String] {
    var r: [String: String] = ["file": (path as NSString).lastPathComponent]
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    do {
        r["playable"] = try await asset.load(.isPlayable) ? "yes" : "NO"
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            r["video"] = "no video track"
            return r
        }
        let chars = try await track.load(.mediaCharacteristics)
        r["hdr"] = chars.contains(.containsHDRVideo) ? "yes" : "no"
        if let fd = try await track.load(.formatDescriptions).first {
            r["codec"] = fourCC(CMFormatDescriptionGetMediaSubType(fd))
            let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
            r["transfer"] = (ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String)?
                .replacingOccurrences(of: "ITU_R_2100_", with: "")
                .replacingOccurrences(of: "SMPTE_ST_2084_", with: "") ?? "-"
            let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
            let dv = atoms.keys.filter { ["dvcC", "dvvC", "dvwC"].contains($0) }.sorted()
            r["dv_box"] = dv.isEmpty ? "-" : dv.joined(separator: ",")
        }
        // 解码首帧
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        reader.add(out)
        reader.startReading()
        if let sb = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sb) {
            let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String
            r["decode"] = "ok"
            r["frame_tf"] = tf?.replacingOccurrences(of: "ITU_R_2100_", with: "")
                .replacingOccurrences(of: "SMPTE_ST_2084_", with: "") ?? "-"
        } else {
            r["decode"] = "FAIL " + (reader.error?.localizedDescription ?? "\(reader.status.rawValue)")
        }
        reader.cancelReading()
    } catch {
        r["error"] = error.localizedDescription
    }
    return r
}

let cols = ["file", "playable", "hdr", "codec", "transfer", "dv_box", "decode", "frame_tf", "error"]
print(cols.joined(separator: "\t"))
for p in CommandLine.arguments.dropFirst() {
    let r = await check(p)
    print(cols.map { r[$0] ?? "" }.joined(separator: "\t"))
}
