// FFmpeg 解封装 + 构造系统能识别的视频格式描述 (CMVideoFormatDescription)。
// 只解封装, 不解码: 压缩数据原样交给系统, 由 VideoToolbox 硬件解码并处理 HDR / 杜比视界。

import AVFoundation
import CoreMedia
import Foundation

let AV_NOPTS: Int64 = Int64.min

struct DoViConfig {
    var profile: Int
    var level: Int
    var rpu: Bool
    var el: Bool
    var bl: Bool
    var compat: Int
    var mdCompression: Int

    /// dvcC / dvvC 盒子内容 (24 字节, 见 Dolby Vision Streams Within the ISO Base Media File Format)
    var boxPayload: Data {
        var b = [UInt8](repeating: 0, count: 24)
        b[0] = 1  // dv_version_major
        b[1] = 0  // dv_version_minor
        let v16 = (profile << 9) | (level << 3) | ((rpu ? 1 : 0) << 2) | ((el ? 1 : 0) << 1) | (bl ? 1 : 0)
        b[2] = UInt8((v16 >> 8) & 0xff)
        b[3] = UInt8(v16 & 0xff)
        b[4] = UInt8(((compat & 0xf) << 4) | ((mdCompression & 0x3) << 2))
        return Data(b)
    }

    var boxName: String { profile <= 7 ? "dvcC" : "dvvC" }
    var label: String { "P\(profile).\(compat)" + (el ? " +EL" : "") }
}

struct StreamInfo {
    var codec: String          // hevc / av1
    var tag: String            // 交给系统的标签: hvc1 / dvh1 / av01
    var width: Int
    var height: Int
    var fps: Double
    var dovi: DoViConfig?
    var transfer: String
    var hasMDCV: Bool
    var hasCLL: Bool
    var duration: Double
    var doviNote: String = ""  // 例如 "P7 → 实时转为 8.1"
}

enum DemuxError: Error, CustomStringConvertible {
    case open(String), noVideo, unsupported(String)
    var description: String {
        switch self {
        case .open(let s): return "打不开文件: \(s)"
        case .noVideo: return "没有视频轨"
        case .unsupported(let s): return "暂不支持: \(s)"
        }
    }
}

enum Packet {
    case video(CMSampleBuffer)
    case audio([CMSampleBuffer])
    case subtitle(SubEvent)
}

struct Track {
    var index: Int32
    var codec: String
    var language: String
    var title: String
    var channels: Int
    var isDefault: Bool
    var label: String {
        var s = codec
        if channels > 0 { s += " \(channels)ch" }
        if !language.isEmpty { s += " [\(language)]" }
        if !title.isEmpty { s += " \(title)" }
        return s
    }
}

final class Demuxer {
    private var fmt: UnsafeMutablePointer<AVFormatContext>?
    private let pkt: UnsafeMutablePointer<AVPacket>
    let streamIndex: Int32
    private(set) var audio: AudioDecoder?
    private(set) var subtitle: SubtitleDecoder?
    private(set) var audioTracks: [Track] = []
    private(set) var subtitleTracks: [Track] = []
    private let path: String
    private var pendingSubs: [SubEvent] = []
    /// 跳转后, 早于这个时间的视频帧只解码不显示, 音频直接丢弃
    var skipUntil: CMTime = .invalid
    /// P7 → 8.1 实时转换
    private var p7Convert = false
    private var nalLenSize = 4
    private(set) var rpuConverted = 0
    private(set) var rpuFailed = 0
    let timeBase: AVRational
    let formatDescription: CMVideoFormatDescription
    let info: StreamInfo

    /// tagOverride: 强制使用某个标签 (hvc1 / dvh1), 用来做对比实验
    init(path: String, tagOverride: String? = nil) throws {
        self.path = path
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, path, nil, nil) == 0, let ctx else { throw DemuxError.open(path) }
        fmt = ctx
        guard avformat_find_stream_info(ctx, nil) >= 0 else { throw DemuxError.open("find_stream_info") }
        let idx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard idx >= 0, let st = ctx.pointee.streams[Int(idx)] else { throw DemuxError.noVideo }
        streamIndex = idx
        timeBase = st.pointee.time_base
        let par = st.pointee.codecpar.pointee
        pkt = av_packet_alloc()

        // 杜比视界配置记录
        var dovi: DoViConfig?
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) {
            let r = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVDOVIDecoderConfigurationRecord.self).pointee
            dovi = DoViConfig(profile: Int(r.dv_profile), level: Int(r.dv_level), rpu: r.rpu_present_flag != 0,
                              el: r.el_present_flag != 0, bl: r.bl_present_flag != 0,
                              compat: Int(r.dv_bl_signal_compatibility_id), mdCompression: Int(r.dv_md_compression))
        }

        guard let extra = par.extradata, par.extradata_size > 0 else {
            throw DemuxError.unsupported("没有 extradata (例如 TS 封装)")
        }
        let extradata = Data(bytes: extra, count: Int(par.extradata_size))

        var codec: String
        var tag: String
        var atomName: String
        switch par.codec_id {
        case AV_CODEC_ID_HEVC:
            guard extradata.first == 1 else { throw DemuxError.unsupported("HEVC extradata 不是 hvcC 格式") }
            codec = "hevc"
            atomName = "hvcC"
            if let d = dovi, d.profile == 7 {
                // P7 (UHD 蓝光双层): 丢掉增强层, 每帧 RPU 用 libdovi 转成 8.1, 系统按 8.1 处理
                p7Convert = true
                dovi = DoViConfig(profile: 8, level: d.level, rpu: true, el: false, bl: true, compat: 1, mdCompression: 0)
            }
            // P5 没有兼容的基础层, 必须用 dvh1, 否则系统会当普通 SDR 解码 (见 docs/round1-results.md)
            tag = (dovi?.profile == 5) ? "dvh1" : "hvc1"
        case AV_CODEC_ID_AV1:
            codec = "av1"
            atomName = "av1C"
            tag = "av01"
        default:
            throw DemuxError.unsupported("编码 \(String(cString: avcodec_get_name(par.codec_id)))")
        }
        if let t = tagOverride { tag = t }

        var ext: [String: Any] = [:]
        var atoms: [String: Any] = [atomName: extradata]
        if let d = dovi, codec == "hevc" { atoms[d.boxName] = d.boxPayload }
        ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms

        // 色彩信息 (P5 的基础层是 IPTPQc2, 不写, 交给系统按 DV 处理)
        var transfer = "-"
        if dovi?.profile != 5 {
            switch par.color_primaries {
            case AVCOL_PRI_BT2020: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            case AVCOL_PRI_BT709: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            default: break
            }
            switch par.color_trc {
            case AVCOL_TRC_SMPTE2084:
                ext[kCMFormatDescriptionExtension_TransferFunction as String] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
                transfer = "PQ"
            case AVCOL_TRC_ARIB_STD_B67:
                ext[kCMFormatDescriptionExtension_TransferFunction as String] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
                transfer = "HLG"
            case AVCOL_TRC_BT709:
                ext[kCMFormatDescriptionExtension_TransferFunction as String] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
                transfer = "BT.709"
            default: break
            }
            switch par.color_space {
            case AVCOL_SPC_BT2020_NCL: ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
            case AVCOL_SPC_BT709: ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
            default: break
            }
        } else {
            transfer = "IPTPQc2 (DV)"
        }
        ext[kCMFormatDescriptionExtension_FullRangeVideo as String] = (par.color_range == AVCOL_RANGE_JPEG)

        // 静态 HDR 元数据 (ST 2086 / CLL), 格式同 mdcv / clli 盒子, 大端
        var hasMDCV = false, hasCLL = false
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA) {
            let m = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
            if m.has_primaries != 0 && m.has_luminance != 0 {
                var d = Data()
                func u16(_ v: Int) { d.append(UInt8((v >> 8) & 0xff)); d.append(UInt8(v & 0xff)) }
                func u32(_ v: Int) { for s in [24, 16, 8, 0] { d.append(UInt8((v >> s) & 0xff)) } }
                func q(_ r: AVRational, _ scale: Double) -> Int { Int((av_q2d(r) * scale).rounded()) }
                let p = m.display_primaries  // FFmpeg 顺序 R,G,B; 盒子顺序 G,B,R
                for c in [p.1, p.2, p.0] { u16(q(c.0, 50000)); u16(q(c.1, 50000)) }
                u16(q(m.white_point.0, 50000)); u16(q(m.white_point.1, 50000))
                u32(q(m.max_luminance, 10000)); u32(q(m.min_luminance, 10000))
                ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String] = d
                hasMDCV = true
            }
        }
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL) {
            let c = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVContentLightMetadata.self).pointee
            let v = [Int(c.MaxCLL), Int(c.MaxFALL)]
            ext[kCMFormatDescriptionExtension_ContentLightLevelInfo as String] =
                Data(v.flatMap { [UInt8(($0 >> 8) & 0xff), UInt8($0 & 0xff)] })
            hasCLL = true
        }

        if codec == "hevc" && extradata.count > 21 { nalLenSize = Int(extradata[21] & 3) + 1 }

        let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        var fd: CMVideoFormatDescription?
        let err = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: code,
                                                 width: par.width, height: par.height,
                                                 extensions: ext as CFDictionary, formatDescriptionOut: &fd)
        guard err == noErr, let fd else { throw DemuxError.unsupported("CMVideoFormatDescriptionCreate 失败 \(err)") }
        formatDescription = fd

        // 音轨和字幕轨列表
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let s = ctx.pointee.streams[k]!.pointee
            let p = s.codecpar.pointee
            func tag(_ key: String) -> String {
                av_dict_get(s.metadata, key, nil, 0).map { String(cString: $0.pointee.value) } ?? ""
            }
            let t = Track(index: Int32(k), codec: String(cString: avcodec_get_name(p.codec_id)),
                          language: tag("language"), title: tag("title"),
                          channels: p.codec_type == AVMEDIA_TYPE_AUDIO ? Int(p.ch_layout.nb_channels) : 0,
                          isDefault: s.disposition & AV_DISPOSITION_DEFAULT != 0)
            if p.codec_type == AVMEDIA_TYPE_AUDIO { audioTracks.append(t) }
            if p.codec_type == AVMEDIA_TYPE_SUBTITLE { subtitleTracks.append(t) }
        }

        let fr = st.pointee.avg_frame_rate.num > 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
        let dur = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0
        info = StreamInfo(codec: codec, tag: tag, width: Int(par.width), height: Int(par.height),
                          fps: fr.den > 0 ? av_q2d(fr) : 0, dovi: dovi, transfer: transfer,
                          hasMDCV: hasMDCV, hasCLL: hasCLL, duration: dur,
                          doviNote: p7Convert ? "源文件 P7 双层 → 实时转为 8.1" : "")

        // 音轨: 优先标记为默认的, 否则第一条
        if let t = audioTracks.first(where: { $0.isDefault }) ?? audioTracks.first { selectAudio(t.index) }
        // 字幕: 优先默认轨, 否则第一条
        if let t = subtitleTracks.first(where: { $0.isDefault }) ?? subtitleTracks.first { selectSubtitle(t.index) }
        updateDiscard()
    }

    /// 切换音轨 (index 为流序号, -1 关闭)。调用方之后应重新跳转到当前时间。
    func selectAudio(_ index: Int32) {
        audio = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] { audio = AudioDecoder(stream: st, index: index) }
        updateDiscard()
    }

    /// 切换字幕轨 (-1 关闭)
    func selectSubtitle(_ index: Int32) {
        subtitle = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] {
            subtitle = SubtitleDecoder(stream: st, index: index,
                                       videoSize: CGSize(width: info.width, height: info.height))
        }
        updateDiscard()
    }

    /// 只读需要的流
    private func updateDiscard() {
        guard let ctx = fmt else { return }
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let keep = Int32(k) == streamIndex || Int32(k) == audio?.index || Int32(k) == subtitle?.index
            ctx.pointee.streams[k]!.pointee.discard = keep ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
    }

    deinit {
        var p: UnsafeMutablePointer<AVPacket>? = pkt
        av_packet_free(&p)
        avformat_close_input(&fmt)
    }

    private func cmTime(_ v: Int64) -> CMTime {
        v == AV_NOPTS ? .invalid : CMTime(value: v * Int64(timeBase.num), timescale: timeBase.den)
    }

    /// 跳转到 t 秒 (落在 t 之前最近的关键帧, 之后用 skipUntil 精确到 t)
    func seek(to t: Double) {
        let ts = Int64(t * Double(AV_TIME_BASE))
        av_seek_frame(fmt, -1, ts, AVSEEK_FLAG_BACKWARD)
        audio?.flush()
        subtitle?.flush()
        skipUntil = CMTime(seconds: t, preferredTimescale: 90000)
        pendingSubs = prerollSubtitles(at: t)
    }

    /// 跳转落在目标之前最近的关键帧, 早于它开始但仍在显示的字幕会漏掉。
    /// 用第二个文件句柄只读字幕轨, 从目标前 10 秒读到目标, 找回这些字幕。
    private func prerollSubtitles(at t: Double, lookback: Double = 10) -> [SubEvent] {
        guard let sd = subtitle else { return [] }
        var c: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&c, path, nil, nil) == 0, let c else { return [] }
        defer { var cc: UnsafeMutablePointer<AVFormatContext>? = c; avformat_close_input(&cc) }
        for k in 0..<Int(c.pointee.nb_streams) {
            c.pointee.streams[k]!.pointee.discard = Int32(k) == sd.index ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        av_seek_frame(c, -1, Int64(max(0, t - lookback) * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        let p = av_packet_alloc()
        defer { var pp = p; av_packet_free(&pp) }
        let tb = c.pointee.streams[Int(sd.index)]!.pointee.time_base
        var events: [SubEvent] = []
        while av_read_frame(c, p) >= 0 {
            defer { av_packet_unref(p) }
            guard p!.pointee.stream_index == sd.index else { continue }
            if p!.pointee.pts != AV_NOPTS && Double(p!.pointee.pts) * av_q2d(tb) > t { break }
            if let ev = sd.decode(p!) { events.append(ev) }
        }
        sd.flush()
        return events
    }

    /// 读取下一个包: 视频包封装成 CMSampleBuffer, 音频包解码成 PCM。读完返回 nil。
    func readPacket() -> Packet? {
        if !pendingSubs.isEmpty { return .subtitle(pendingSubs.removeFirst()) }
        while true {
            if av_read_frame(fmt, pkt) < 0 {
                if let a = audio { let tail = a.decode(nil, skipUntil: skipUntil); if !tail.isEmpty { return .audio(tail) } }
                return nil
            }
            defer { av_packet_unref(pkt) }
            if let a = audio, pkt.pointee.stream_index == a.index {
                let bufs = a.decode(pkt, skipUntil: skipUntil)
                if !bufs.isEmpty { return .audio(bufs) }
                continue
            }
            if let sd = subtitle, pkt.pointee.stream_index == sd.index {
                if let ev = sd.decode(pkt) { return .subtitle(ev) }
                continue
            }
            guard pkt.pointee.stream_index == streamIndex, pkt.pointee.size > 0 else { continue }
            if let sb = makeVideoSample() { return .video(sb) }
        }
    }

    /// P7 → 8.1: 丢掉增强层 (包在 NAL 63 里), RPU (NAL 62) 用 libdovi 转换, 基础层原样保留
    private func convertP7(_ src: UnsafePointer<UInt8>, _ size: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(size)
        var p = 0
        func putLen(_ n: Int) { for k in stride(from: nalLenSize - 1, through: 0, by: -1) { out.append(UInt8((n >> (8 * k)) & 0xff)) } }
        while p + nalLenSize <= size {
            var n = 0
            for k in 0..<nalLenSize { n = (n << 8) | Int(src[p + k]) }
            p += nalLenSize
            guard n >= 2, p + n <= size else { break }
            let nal = src + p
            p += n
            let type = (nal[0] >> 1) & 0x3f
            let layer = ((nal[0] & 1) << 5) | (nal[1] >> 3)
            if type == 63 || layer != 0 { continue }          // 增强层
            if type == 62 {                                   // RPU
                guard let rpu = dovi_parse_unspec62_nalu(nal, n) else { rpuFailed += 1; continue }
                defer { dovi_rpu_free(rpu) }
                if dovi_rpu_get_error(rpu) != nil || dovi_convert_rpu_with_mode(rpu, 2) != 0 { rpuFailed += 1; continue }
                guard let d = dovi_write_unspec62_nalu(rpu) else { rpuFailed += 1; continue }
                defer { dovi_data_free(d) }
                putLen(Int(d.pointee.len))
                out.append(contentsOf: UnsafeBufferPointer(start: d.pointee.data, count: Int(d.pointee.len)))
                rpuConverted += 1
                continue
            }
            putLen(n)
            out.append(contentsOf: UnsafeBufferPointer(start: nal, count: n))
        }
        return out
    }

    private func makeVideoSample() -> CMSampleBuffer? {
        var converted: [UInt8]?
        if p7Convert { converted = convertP7(pkt.pointee.data, Int(pkt.pointee.size)) }
        let size = converted?.count ?? Int(pkt.pointee.size)
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: size,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
              let bb else { return nil }
        if let converted {
            CMBlockBufferReplaceDataBytes(with: converted, blockBuffer: bb, offsetIntoDestination: 0, dataLength: size)
        } else {
            CMBlockBufferReplaceDataBytes(with: pkt.pointee.data, blockBuffer: bb, offsetIntoDestination: 0, dataLength: size)
        }

        let pts = pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts
        let ptsTime = cmTime(pts)
        var timing = CMSampleTimingInfo(duration: pkt.pointee.duration > 0 ? cmTime(pkt.pointee.duration) : .invalid,
                                        presentationTimeStamp: ptsTime,
                                        decodeTimeStamp: cmTime(pkt.pointee.dts))
        var sampleSize = size
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb,
                                        formatDescription: formatDescription, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                                        sampleBufferOut: &sb) == noErr, let sb else { return nil }
        let notSync = pkt.pointee.flags & AV_PKT_FLAG_KEY == 0
        let hidden = skipUntil.isValid && ptsTime.isValid && ptsTime < skipUntil
        if notSync || hidden,
           let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            if notSync {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if hidden {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sb
    }
}
