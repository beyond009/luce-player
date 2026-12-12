// FFmpeg 解封装 + 构造系统能识别的视频格式描述 (CMVideoFormatDescription)。
// 只解封装, 不解码: 压缩数据原样交给系统, 由 VideoToolbox 硬件解码并处理 HDR / 杜比视界。

import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// 强制所有格式走软件解码 (测试用, 命令行 --sw)
var forceSoftwareDecode = false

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
    /// MDCV / CLL came from the bitstream (SEI or AV1 metadata), not the container
    var hdrInBitstream = false
    var doviNote: String = ""
    var decoder: String = ""   // 系统硬件解码 / FFmpeg 软件解码  // 例如 "P7 → 实时转为 8.1"
    /// 像素宽高比 (非方形像素: DVD 变形宽银幕 32:27、HDV 1440×1080 4:3…), 1 = 方形
    var sar: Double = 1
    /// 显示时逆时针旋转的角度 (手机竖拍视频: -90 = 顺时针转 90°), 只取 0 / ±90 / 180
    var rotation: Int = 0
    /// 按像素宽高比和旋转修正后的显示尺寸
    var displaySize: CGSize {
        let w = Double(width) * sar, h = Double(height)
        return rotation % 180 != 0 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
}

enum DemuxError: Error, CustomStringConvertible {
    case open(String), noVideo, unsupported(String), cancelled
    var description: String {
        switch self {
        case .open(let s): return String(localized: "打不开: \(s)")
        case .cancelled: return String(localized: "已取消")
        case .noVideo: return String(localized: "没有可以播放的视频或音频")
        case .unsupported(let s): return String(localized: "暂不支持: \(s)")
        }
    }
}

enum Packet {
    case video(CMSampleBuffer)
    case audio([CMSampleBuffer])
    case subtitle(SubEvent)
}

struct Chapter {
    var title: String
    var start: Double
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
    private(set) var chapters: [Chapter] = []
    /// MKV 附件里的字体 (ASS 字幕用)
    private(set) var fonts: [(name: String, data: Data)] = []
    /// 关闭后 AC3/EAC3 也解码成 PCM (倍速播放时需要, 压缩音频不能变速)
    var preferPassthrough = true
    /// 交给 FFmpeg 的地址: 本地文件是路径, 网络是 URL 字符串
    private let path: String
    /// 网络来源 (http/https/rtsp…, 或者挂载在本机的网络磁盘): 读取会阻塞、会失败, 需要更大的缓冲
    let isNetwork: Bool
    /// 远程地址 (不是挂载的网络磁盘)
    let isRemoteURL: Bool
    let interrupt: IOInterrupt
    /// 上次 av_read_frame 的返回值 (< 0 时 readPacket 返回 nil): 用来区分读完、被中断和网络错误
    private(set) var readError: Int32 = 0
    /// 读到"结尾"时还没读到文件大小那么多字节: 网络连接中途断了, 不是真的播完
    var endedEarly: Bool {
        guard let pb = fmt?.pointee.pb else { return false }
        let size = avio_size(pb)
        return size > 0 && avio_tell(pb) < size - (1 << 20)
    }
    /// 已从输入读到的字节数 (用来算下载速度)
    var bytesRead: Int64 { fmt?.pointee.pb?.pointee.bytes_read ?? 0 }
    private var pendingSubs: [SubEvent] = []
    /// 跳转后, 早于这个时间的视频帧只解码不显示, 音频直接丢弃
    var skipUntil: CMTime = .invalid
    /// P7 → 8.1 实时转换
    private var p7Convert = false
    private var nalLenSize = 4
    private(set) var rpuConverted = 0
    private(set) var rpuFailed = 0
    /// Dolby Vision P5: each frame's RPU, kept so stills can be converted to RGB (see DoviMapper)
    let rpuLog = RPULog()
    private var keepRPUs = false
    let timeBase: AVRational
    /// 硬件路径: 交给系统的格式描述; 软件路径为 nil
    let formatDescription: CMVideoFormatDescription?
    /// 码流是 Annex-B (起始码分隔, 例如 TS/M2TS), 送给系统前要转成长度前缀
    private var annexB = false
    private var swDecoder: SoftwareVideoDecoder?
    private var pendingVideo: [CMSampleBuffer] = []
    private var swDrained = false
    private(set) var info: StreamInfo
    /// 纯音频文件 (mp3 / flac…, 或只有专辑封面图的音频): 没有视频轨, streamIndex = -1
    private(set) var audioOnly = false
    /// 专辑封面 (音频文件里附带的图片, JPEG/PNG 原始数据)
    private(set) var coverArt: Data?
    /// 视频流第一帧的时间 (秒, 不知道时为 0)。TS / M2TS 常不从 0 开始, 逐帧时用来对齐帧网格
    private(set) var videoStart: Double = 0
    /// 文件的元数据 (title / artist / album 等, 键名小写), 给系统"正在播放"用
    private(set) var tags: [String: String] = [:]

    /// True when the video goes to the system decoder (compressed samples); false for FFmpeg software decoding or audio-only
    var usesSystemDecoder: Bool { formatDescription != nil }

    convenience init(path: String, tagOverride: String? = nil) throws {
        try self.init(url: URL(fileURLWithPath: path), tagOverride: tagOverride)
    }

    /// url: 本地文件或网络地址 (http/https/rtsp/rtmp/ftp…)。网络打开可能要几秒, 应在后台线程调用;
    /// 打开过程中把 interrupt.abort 设为 true 可以立刻取消。
    /// tagOverride: 强制使用某个标签 (hvc1 / dvh1), 用来做对比实验
    /// softwareVideo: decode video with FFmpeg even when the system could take it (fallback after the system decoder failed on this file)
    init(url: URL, interrupt: IOInterrupt = IOInterrupt(), tagOverride: String? = nil, softwareVideo: Bool = false) throws {
        self.interrupt = interrupt
        isRemoteURL = !url.isFileURL
        path = url.isFileURL ? url.path : url.absoluteString
        isNetwork = isRemoteURL || NetSource.isOnNetworkVolume(url)
        let name = url.isFileURL ? url.lastPathComponent : NetSource.displayString(url)
        var ctx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        ctx?.pointee.interrupt_callback = interrupt.callback
        var opts: OpaquePointer?
        if isRemoteURL { NetSource.ffmpegOptions(for: url).forEach { av_dict_set(&opts, $0.key, $0.value, 0) } }
        defer { av_dict_free(&opts) }
        // 打开和探测阶段最多 20 秒 (服务器不回应时不至于一直等)
        interrupt.setDeadline(isRemoteURL ? 20 : nil)
        defer { interrupt.setDeadline(nil) }
        // http: 先不带自动重连试连一次。带了重连, 地址错误/拒绝连接也要重试十几秒才报错
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            var probeOpts: OpaquePointer?
            av_dict_set(&probeOpts, "rw_timeout", "15000000", 0)
            let netOpts = NetSource.ffmpegOptions(for: url)
            av_dict_set(&probeOpts, "user_agent", netOpts["user_agent"], 0)
            if let proxy = netOpts["http_proxy"] { av_dict_set(&probeOpts, "http_proxy", proxy, 0) }
            var cb = interrupt.callback
            var pb: UnsafeMutablePointer<AVIOContext>?
            let pr = avio_open2(&pb, path, AVIO_FLAG_READ, &cb, &probeOpts)
            av_dict_free(&probeOpts)
            avio_closep(&pb)
            if pr < 0 {
                avformat_free_context(ctx)
                if interrupt.abort { throw DemuxError.cancelled }
                throw DemuxError.open("\(name)\n\(interrupt.timedOut ? String(localized: "连接超时") : ffErrorString(pr))")
            }
        }
        let r = avformat_open_input(&ctx, path, nil, &opts)
        guard r == 0, let ctx else {   // 失败时 FFmpeg 已经释放 ctx
            if interrupt.abort { throw DemuxError.cancelled }
            throw DemuxError.open("\(name)\n\(interrupt.timedOut ? String(localized: "连接超时") : ffErrorString(r))")
        }
        fmt = ctx
        let r2 = avformat_find_stream_info(ctx, nil)
        guard r2 >= 0 else {
            var c: UnsafeMutablePointer<AVFormatContext>? = ctx; avformat_close_input(&c)
            if interrupt.abort { throw DemuxError.cancelled }
            throw DemuxError.open(String(localized: "\(name)\n读取流信息失败: \(interrupt.timedOut ? String(localized: "超时") : ffErrorString(r2))"))
        }
        // 专辑封面: 附带的图片 "视频流" 不当作视频播放
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let s = ctx.pointee.streams[k]!.pointee
            if s.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, s.attached_pic.size > 0, coverArt == nil {
                coverArt = Data(bytes: s.attached_pic.data, count: Int(s.attached_pic.size))
            }
        }
        var idx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        if idx >= 0, ctx.pointee.streams[Int(idx)]!.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { idx = -1 }
        guard idx >= 0, let st = ctx.pointee.streams[Int(idx)] else {
            // 没有视频: 有音轨就按纯音频播放
            let aidx = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
            guard aidx >= 0 else {
                var c: UnsafeMutablePointer<AVFormatContext>? = ctx; avformat_close_input(&c)
                fmt = nil
                throw DemuxError.noVideo
            }
            streamIndex = -1
            timeBase = ctx.pointee.streams[Int(aidx)]!.pointee.time_base
            pkt = av_packet_alloc()
            formatDescription = nil
            audioOnly = true
            let dur = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0
            info = StreamInfo(codec: "-", tag: "-", width: 0, height: 0, fps: 0, dovi: nil, transfer: "-",
                              hasMDCV: false, hasCLL: false, duration: dur, decoder: String(localized: "纯音频"))
            finishSetup(ctx)
            return
        }
        streamIndex = idx
        timeBase = st.pointee.time_base
        if st.pointee.start_time != Int64.min {   // AV_NOPTS_VALUE
            videoStart = Double(st.pointee.start_time) * av_q2d(st.pointee.time_base)
        }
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

        let extradata: Data = par.extradata.map { Data(bytes: $0, count: Int(par.extradata_size)) } ?? Data()
        let isAnnexB = extradata.starts(with: [0, 0, 1]) || extradata.starts(with: [0, 0, 0, 1])
        let isLengthPrefixed = extradata.first == 1

        // 选择路径: 系统能硬件解码的走硬件, 其余走 FFmpeg 软件解码
        var codec = String(cString: avcodec_get_name(par.codec_id))
        var tag = "-"
        var atomName: String?
        var native = false
        switch par.codec_id {
        case AV_CODEC_ID_HEVC:
            codec = "hevc"
            native = isLengthPrefixed || isAnnexB
            atomName = isLengthPrefixed ? "hvcC" : nil
            if let d = dovi, d.profile == 7 {
                // P7 (UHD 蓝光双层): 丢掉增强层, 每帧 RPU 用 libdovi 转成 8.1, 系统按 8.1 处理
                p7Convert = true
                dovi = DoViConfig(profile: 8, level: d.level, rpu: true, el: false, bl: true, compat: 1, mdCompression: 0)
            }
            // P5 没有兼容的基础层, 必须用 dvh1, 否则系统会当普通 SDR 解码 (见 docs/comparison.md)
            tag = (dovi?.profile == 5) ? "dvh1" : "hvc1"
        case AV_CODEC_ID_H264:
            codec = "h264"
            // High 10 / 4:2:2 / 4:4:4 (profile >= 110) 系统不能硬件解码。
            // profile 里带标志位 (Constrained = 1<<9, Intra = 1<<11), 例如 Constrained Baseline = 66|512 = 578, 先去掉再比
            let baseProfile = par.profile & ~Int32((1 << 9) | (1 << 11))
            native = (isLengthPrefixed || isAnnexB) && baseProfile < 110
            atomName = isLengthPrefixed ? "avcC" : nil
            tag = "avc1"
        case AV_CODEC_ID_AV1:
            codec = "av1"
            // M3 及以后有 AV1 硬件解码; M1/M2 走软件 (dav1d)
            native = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) && !extradata.isEmpty
            atomName = "av1C"
            tag = "av01"
        default:
            native = false
        }
        // Interlaced video: the system shows the fields woven together (combing), so decode it with FFmpeg and run bwdif.
        // MPEG-2 / VC-1 already go that way; their field order is often unknown until decoding, and bwdif leaves
        // progressive frames alone, so those get the deinterlacer whenever the order is not known to be progressive.
        let fo = par.field_order
        let interlaced = fo == AV_FIELD_TT || fo == AV_FIELD_BB || fo == AV_FIELD_TB || fo == AV_FIELD_BT
        let maybeInterlaced = fo == AV_FIELD_UNKNOWN
            && [AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_VC1].contains(par.codec_id)
        if deinterlaceEnabled && interlaced { native = false }
        if forceSoftwareDecode || softwareVideo { native = false }
        if !native { dovi = nil; p7Convert = false }
        if let t = tagOverride { tag = t }
        keepRPUs = dovi?.profile == 5

        var ext: [String: Any] = [:]

        // 色彩信息 (P5 的基础层是 IPTPQc2, 不写, 交给系统按 DV 处理)
        var transfer = "-"
        if dovi?.profile != 5 {
            switch par.color_primaries {
            case AVCOL_PRI_BT2020: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            case AVCOL_PRI_BT709: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            case AVCOL_PRI_BT470BG: ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_EBU_3213
            case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M:
                ext[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_SMPTE_C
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
            case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M:
                ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] = kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
            default: break
            }
            // 没写色彩信息的视频按 SDR 处理: 高清 BT.709, 标清 BT.601 (NTSC/PAL 原色)
            // 否则系统会按屏幕的广色域显示, 颜色偏艳
            // HDR (PQ / HLG) with the primaries or matrix left out is BT.2020 in practice; BT.709 would wash it out
            let sd = par.height < 720
            let hdr = transfer == "PQ" || transfer == "HLG"
            if ext[kCMFormatDescriptionExtension_ColorPrimaries as String] == nil {
                ext[kCMFormatDescriptionExtension_ColorPrimaries as String] =
                    hdr ? kCMFormatDescriptionColorPrimaries_ITU_R_2020
                        : !sd ? kCMFormatDescriptionColorPrimaries_ITU_R_709_2
                        : (par.height == 576 ? kCMFormatDescriptionColorPrimaries_EBU_3213 : kCMFormatDescriptionColorPrimaries_SMPTE_C)
            }
            if ext[kCMFormatDescriptionExtension_TransferFunction as String] == nil {
                ext[kCMFormatDescriptionExtension_TransferFunction as String] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
                if transfer == "-" { transfer = String(localized: "BT.709 (默认)") }
            }
            if ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] == nil {
                ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] =
                    hdr ? kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
                        : sd ? kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4 : kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
            }
        } else {
            transfer = "IPTPQc2 (DV)"
        }
        ext[kCMFormatDescriptionExtension_FullRangeVideo as String] = (par.color_range == AVCOL_RANGE_JPEG)
        // Match the format description AVFoundation builds when it reads MP4 itself (bit depth, field count, chroma location, pixel aspect ratio).
        // Not required for correct display, but keeps us on the same well-trodden path as AVPlayer.
        if let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)) {
            ext[kCMFormatDescriptionExtension_BitsPerComponent as String] = Int(desc.pointee.comp.0.depth)
        } else if par.bits_per_raw_sample > 0 {
            ext[kCMFormatDescriptionExtension_BitsPerComponent as String] = Int(par.bits_per_raw_sample)
        }
        switch par.field_order {
        case AV_FIELD_TT, AV_FIELD_TB:
            ext[kCMFormatDescriptionExtension_FieldCount as String] = 2
            ext[kCMFormatDescriptionExtension_FieldDetail as String] = kCMFormatDescriptionFieldDetail_TemporalTopFirst
        case AV_FIELD_BB, AV_FIELD_BT:
            ext[kCMFormatDescriptionExtension_FieldCount as String] = 2
            ext[kCMFormatDescriptionExtension_FieldDetail as String] = kCMFormatDescriptionFieldDetail_TemporalBottomFirst
        default:
            ext[kCMFormatDescriptionExtension_FieldCount as String] = 1
        }
        let chroma: CFString? = {
            switch par.chroma_location {
            case AVCHROMA_LOC_LEFT: return kCMFormatDescriptionChromaLocation_Left
            case AVCHROMA_LOC_CENTER: return kCMFormatDescriptionChromaLocation_Center
            case AVCHROMA_LOC_TOPLEFT: return kCMFormatDescriptionChromaLocation_TopLeft
            case AVCHROMA_LOC_TOP: return kCMFormatDescriptionChromaLocation_Top
            case AVCHROMA_LOC_BOTTOMLEFT: return kCMFormatDescriptionChromaLocation_BottomLeft
            case AVCHROMA_LOC_BOTTOM: return kCMFormatDescriptionChromaLocation_Bottom
            default: return nil
            }
        }()
        if let chroma {
            ext[kCMFormatDescriptionExtension_ChromaLocationTopField as String] = chroma
            ext[kCMFormatDescriptionExtension_ChromaLocationBottomField as String] = chroma
        }
        let psar = par.sample_aspect_ratio
        ext[kCMFormatDescriptionExtension_PixelAspectRatio as String] = [
            kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String: psar.num > 0 && psar.den > 0 ? Int(psar.num) : 1,
            kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String: psar.num > 0 && psar.den > 0 ? Int(psar.den) : 1,
        ]

        // 静态 HDR 元数据 (ST 2086 / CLL), 格式同 mdcv / clli 盒子, 大端
        var hasMDCV = false, hasCLL = false
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA) {
            let m = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
            if m.has_primaries != 0 && m.has_luminance != 0 && av_q2d(m.max_luminance) > 0 {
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
        // Not in the container: look in the first video packet (SEI / AV1 metadata OBU), see HDRMetadata.swift.
        // The packets read on the way are played from the replay queue, so nothing is lost.
        var preread: [UnsafeMutablePointer<AVPacket>] = []
        var hdrFromBitstream = false
        if (transfer == "PQ" || transfer == "HLG") && (!hasMDCV || !hasCLL) && ["hevc", "h264", "av1"].contains(codec) {
            let lengthSize: Int
            switch codec {
            case "hevc": lengthSize = isAnnexB ? 0 : (extradata.count > 21 ? Int(extradata[21] & 3) + 1 : 4)
            case "h264": lengthSize = isAnnexB ? 0 : (extradata.count > 4 ? Int(extradata[4] & 3) + 1 : 4)
            default: lengthSize = 0
            }
            for _ in 0..<500 {
                guard let p = av_packet_alloc() else { break }
                if av_read_frame(ctx, p) < 0 { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); break }
                preread.append(p)
                guard p.pointee.stream_index == idx else { continue }
                if p.pointee.size > 0, let data = p.pointee.data {
                    let found = BitstreamHDR.find(in: data, count: Int(p.pointee.size), codec: codec, lengthSize: lengthSize)
                    if !hasMDCV, let d = found.mdcv {
                        ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String] = d
                        hasMDCV = true; hdrFromBitstream = true
                    }
                    if !hasCLL, let d = found.cll {
                        ext[kCMFormatDescriptionExtension_ContentLightLevelInfo as String] = d
                        hasCLL = true; hdrFromBitstream = true
                    }
                }
                break
            }
        }
        replay = preread

        var decoderLabel = String(localized: "系统硬件解码")
        if native {
            var fd: CMVideoFormatDescription?
            if isAnnexB {
                // Annex-B: 从码流里的参数集 (VPS/SPS/PPS) 建格式描述, 包数据之后逐个转成 4 字节长度前缀
                annexB = true
                nalLenSize = 4
                // Dolby Vision in TS/M2TS: the configuration box and the dvh1 tag (Profile 5) must be carried over too,
                // or the system plays it as plain HDR10 (P8, converted P7) or with wrong colours (P5)
                var dvAtoms: [String: Any] = [:]
                if let d = dovi, codec == "hevc" { dvAtoms[d.boxName] = d.boxPayload }
                let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                fd = try Self.formatFromParameterSets(extradata, hevc: codec == "hevc", extra: ext,
                                                      atoms: dvAtoms, codecType: codec == "hevc" ? code : nil)
            } else {
                if codec == "hevc" && extradata.count > 21 { nalLenSize = Int(extradata[21] & 3) + 1 }
                if codec == "h264" && extradata.count > 4 { nalLenSize = Int(extradata[4] & 3) + 1 }
                var atoms: [String: Any] = [atomName!: extradata]
                if let d = dovi, codec == "hevc" { atoms[d.boxName] = d.boxPayload }
                ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms
                let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let err = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: code,
                                                         width: par.width, height: par.height,
                                                         extensions: ext as CFDictionary, formatDescriptionOut: &fd)
                guard err == noErr else { throw DemuxError.unsupported(String(localized: "CMVideoFormatDescriptionCreate 失败 \(err)")) }
            }
            formatDescription = fd
        } else {
            // 软件解码: 色彩/HDR 信息作为每帧画面的附加属性
            let keys: [CFString] = [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                                    kCVImageBufferYCbCrMatrixKey, kCVImageBufferMasteringDisplayColorVolumeKey,
                                    kCVImageBufferContentLightLevelInfoKey]
            var att: [String: Any] = [:]
            for k in keys { if let v = ext[k as String] { att[k as String] = v } }
            guard let sw = SoftwareVideoDecoder(stream: st, attachments: att,
                                                deinterlace: deinterlaceEnabled && (interlaced || maybeInterlaced)) else {
                throw DemuxError.unsupported(String(localized: "找不到 \(codec) 解码器"))
            }
            swDecoder = sw
            formatDescription = nil
            tag = "-"
            decoderLabel = String(localized: "FFmpeg 软件解码 (\(sw.decoderName))")
            if sw.deinterlacing { decoderLabel += " · " + String(localized: "去隔行 (bwdif)") }
        }

        let fr = st.pointee.avg_frame_rate.num > 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
        let dur = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0
        info = StreamInfo(codec: codec, tag: tag, width: Int(par.width), height: Int(par.height),
                          fps: fr.den > 0 ? av_q2d(fr) : 0, dovi: dovi, transfer: transfer,
                          hasMDCV: hasMDCV, hasCLL: hasCLL, duration: dur,
                          doviNote: p7Convert ? String(localized: "源文件 P7 双层 → 实时转为 8.1") : "",
                          decoder: decoderLabel)
        info.hdrInBitstream = hdrFromBitstream
        let sar = av_guess_sample_aspect_ratio(ctx, st, nil)
        if sar.num > 0 && sar.den > 0 {
            let v = av_q2d(sar)
            if v > 0.2 && v < 5 && abs(v - 1) > 0.01 { info.sar = v }
        }
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
           sd.pointee.size >= 36 {
            let deg = av_display_rotation_get(UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: Int32.self))
            if deg.isFinite {
                var r = Int((deg / 90).rounded()) * 90 % 360
                if r > 180 { r -= 360 }
                if r <= -180 { r += 360 }
                info.rotation = r
            }
        }
        finishSetup(ctx)
    }

    /// 音轨 / 字幕轨 / 字体 / 章节列表, 并选默认音轨和字幕 (视频和纯音频共用)
    /// 首选语言里最合适的一条 (同样合适时优先默认轨, 再按顺序)
    private static func preferred(_ tracks: [Track], _ langID: String) -> Track? {
        guard let lang = TrackLanguage.find(langID) else { return nil }
        let scored = tracks.map { ($0, lang.score(language: $0.language, title: $0.title)) }.filter { $0.1 > 0 }
        return scored.max { a, b in a.1 != b.1 ? a.1 < b.1 : (!a.0.isDefault && b.0.isDefault) }?.0
    }

    private func finishSetup(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        // 元数据: 先读容器 (MP3 的 ID3), 纯音频缺的再从音频流补 (MKV / MP4 / FLAC 有时只写在流上)。
        // 视频文件不读流上的: 那里的 title 是音轨名 (例如 "DTS-HD MA 5.1"), 不是片名
        func readTags(_ dict: OpaquePointer?) {
            var e: UnsafePointer<AVDictionaryEntry>? = nil
            while let t = av_dict_iterate(dict, e) {
                let k = String(cString: t.pointee.key).lowercased()
                let v = String(cString: t.pointee.value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && tags[k] == nil { tags[k] = v }
                e = t
            }
        }
        readTags(ctx.pointee.metadata)
        for k in 0..<Int(ctx.pointee.nb_streams) where audioOnly && ctx.pointee.streams[k]!.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
            readTags(ctx.pointee.streams[k]!.pointee.metadata)
        }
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
            if p.codec_type == AVMEDIA_TYPE_ATTACHMENT, let ex = p.extradata, p.extradata_size > 0 {
                let name = tag("filename").lowercased()
                let mime = tag("mimetype").lowercased()
                if mime.contains("font") || mime.contains("truetype") || mime.contains("opentype")
                    || [".ttf", ".otf", ".ttc", ".otc"].contains(where: { name.hasSuffix($0) }) {
                    fonts.append((tag("filename"), Data(bytes: ex, count: Int(p.extradata_size))))
                }
            }
        }

        // 章节
        for k in 0..<Int(ctx.pointee.nb_chapters) {
            guard let c = ctx.pointee.chapters[k]?.pointee else { continue }
            let title = av_dict_get(c.metadata, "title", nil, 0).map { String(cString: $0.pointee.value) } ?? String(localized: "第 \(k + 1) 章")
            chapters.append(Chapter(title: title, start: Double(c.start) * av_q2d(c.time_base)))
        }

        // 音轨: 设置里的首选语言, 否则标记为默认的, 否则第一条
        if let t = Self.preferred(audioTracks, Prefs.preferredAudioLanguage)
            ?? audioTracks.first(where: { $0.isDefault }) ?? audioTracks.first { selectAudio(t.index) }
        // 字幕: 设置里选了"不显示"就关掉; 否则首选语言, 默认轨, 第一条
        if Prefs.preferredSubtitleLanguage == "off" {
            selectSubtitle(-1)
        } else if let t = Self.preferred(subtitleTracks, Prefs.preferredSubtitleLanguage)
            ?? subtitleTracks.first(where: { $0.isDefault }) ?? subtitleTracks.first { selectSubtitle(t.index) }
        updateDiscard()
    }

    /// 切换音轨 (index 为流序号, -1 关闭)。调用方之后应重新跳转到当前时间。
    func selectAudio(_ index: Int32) {
        audio = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] {
            audio = AudioDecoder(stream: st, index: index, passthroughAllowed: preferPassthrough)
        }
        updateDiscard()
        publishSelection()
    }

    /// 切换字幕轨 (-1 关闭)
    func selectSubtitle(_ index: Int32) {
        subtitle = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] {
            subtitle = SubtitleDecoder(stream: st, index: index,
                                       videoSize: CGSize(width: info.width, height: info.height))
        }
        updateDiscard()
        publishSelection()
    }

    // MARK: Selected tracks, for the main thread
    // `audio` and `subtitle` belong to the reading thread (track switches run there and replace them).
    // The UI reads this snapshot instead: reading the decoders themselves from the main thread races with a switch.
    struct TrackSelection {
        var audioIndex: Int32?
        var audioLabel: String?
        var subtitleIndex: Int32?
        var subtitleIsASS = false
        var subtitleIsBitmap = false
        var subtitleHeader = Data()
    }
    private let selectionLock = NSLock()
    private var _selection = TrackSelection()
    var selection: TrackSelection {
        selectionLock.lock(); defer { selectionLock.unlock() }
        return _selection
    }
    private func publishSelection() {
        let s = TrackSelection(audioIndex: audio?.index, audioLabel: audio?.label, subtitleIndex: subtitle?.index,
                               subtitleIsASS: subtitle?.isASS ?? false, subtitleIsBitmap: subtitle?.isBitmap ?? false,
                               subtitleHeader: subtitle?.header ?? Data())
        selectionLock.lock(); _selection = s; selectionLock.unlock()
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
        clearReplay()
        var p: UnsafeMutablePointer<AVPacket>? = pkt
        av_packet_free(&p)
        avformat_close_input(&fmt)
    }

    private func cmTime(_ v: Int64) -> CMTime {
        v == AV_NOPTS ? .invalid : CMTime(value: v * Int64(timeBase.num), timescale: timeBase.den)
    }

    /// 跳转到 t 秒 (落在 t 之前最近的关键帧, 之后用 skipUntil 精确到 t)
    func seek(to t: Double) {
        if streamIndex >= 0 {
            seekToKeyframe(t)
        } else {
            av_seek_frame(fmt, -1, Int64(t * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        }
        audio?.flush()
        subtitle?.flush()
        swDecoder?.flush()
        pendingVideo.removeAll()
        swDrained = false
        skipUntil = CMTime(seconds: t, preferredTimescale: 90000)
        pendingSubs = prerollSubtitles(at: t)
    }

    // MARK: 跳到关键帧

    /// 跳转后先读出来、还没交出去的包 (readPacket 先用这些)
    private var replay: [UnsafeMutablePointer<AVPacket>] = []

    private func clearReplay() {
        for p in replay { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        replay.removeAll()
    }

    /// 没有关键帧索引的格式 (TS / M2TS / MPEG-PS) 按时间戳跳转会落在任意帧上, 从非关键帧开始解码画面是坏的。
    /// 跳过去之后往下读到第一个视频关键帧: 关键帧不晚于 t 就从它开始; 晚于 t 或一直没有 (中间那段没有关键帧)
    /// 就往前多退一些再跳 (2、4、8… 32 秒, 最后退到文件开头)。读到的音频 / 字幕包留着, 早于 t 的之后照常被 skipUntil 丢掉。
    /// MKV / MP4 本来就落在关键帧上, 第一个视频包就是关键帧, 只多读一两个包。
    private func seekToKeyframe(_ t: Double) {
        let st = fmt!.pointee.streams[Int(streamIndex)]!
        let tb = st.pointee.time_base
        /// Read on to the first video keyframe; earlier non-video packets go to the replay queue. Returns its time, nil if none
        func scanToKeyframe(limit: Int) -> Double? {
            for _ in 0..<limit {
                guard let p = av_packet_alloc() else { return nil }
                if av_read_frame(fmt, p) < 0 { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); return nil }
                if p.pointee.stream_index != streamIndex {
                    // Keep only the most recent non-video packets (anything far before t is dropped later anyway)
                    replay.append(p)
                    if replay.count > 4000 { var q: UnsafeMutablePointer<AVPacket>? = replay.removeFirst(); av_packet_free(&q) }
                    continue
                }
                if p.pointee.flags & AV_PKT_FLAG_KEY == 0 {   // video before the keyframe cannot be decoded: drop it
                    var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); continue
                }
                replay.append(p)
                let ts = p.pointee.pts != AV_NOPTS ? p.pointee.pts : p.pointee.dts
                return ts == AV_NOPTS ? t : Double(ts) * av_q2d(tb)
            }
            return nil
        }
        // Step back further and further until a keyframe at or before t turns up (2, 4 … 32 s), then from the start.
        // Files whose keyframes are far apart (broadcast recordings; some have one only at the very start) must still
        // show a picture after a seek instead of none at all.
        for back in [0.0, 2, 4, 8, 16, 32] where t - back > videoStart {
            clearReplay()
            av_seek_frame(fmt, -1, Int64((t - back) * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
            if let k = scanToKeyframe(limit: 20_000), k <= t + 0.001 { return }
        }
        // From the start. Timestamp seeking in TS is approximate and can land just past the first keyframe,
        // so if that finds nothing, go to byte 0 where formats without an index allow it
        clearReplay()
        av_seek_frame(fmt, -1, Int64(videoStart * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        if scanToKeyframe(limit: 200_000) != nil { return }
        if let f = fmt?.pointee.iformat, f.pointee.flags & AVFMT_NO_BYTE_SEEK == 0 {
            clearReplay()
            av_seek_frame(fmt, -1, 0, AVSEEK_FLAG_BYTE)
            _ = scanToKeyframe(limit: 200_000)
        }
    }

    /// 网络读取出错后接着读: 跳到已读到的位置 t (http 会重新发起带 Range 的请求)。
    /// t 之前 (含 t) 的帧已经送出去了, 只解码不显示; 字幕不补读。
    func reconnect(at t: Double) {
        let ts = Int64(t * Double(AV_TIME_BASE))
        clearReplay()
        avformat_flush(fmt)
        let r = av_seek_frame(fmt, -1, ts, AVSEEK_FLAG_BACKWARD)
        if r < 0 { readError = r }
        fmt?.pointee.pb?.pointee.error = 0
        fmt?.pointee.pb?.pointee.eof_reached = 0
        audio?.flush()
        swDecoder?.flush()
        pendingVideo.removeAll()
        swDrained = false
        skipUntil = CMTime(seconds: t + 0.001, preferredTimescale: 90000)
    }

    /// 跳转落在目标之前最近的关键帧, 早于它开始但仍在显示的字幕会漏掉。
    /// 用第二个文件句柄只读字幕轨, 从目标前 10 秒读到目标, 找回这些字幕。
    private func prerollSubtitles(at t: Double, lookback: Double = 10) -> [SubEvent] {
        // 网络来源不做: 要再开一个连接并下载目标前 10 秒的全部数据, 代价太大
        guard let sd = subtitle, !isNetwork else { return [] }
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
        if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
        while true {
            let r: Int32
            if !replay.isEmpty {   // 跳转时先读出来的包
                var q: UnsafeMutablePointer<AVPacket>? = replay.removeFirst()
                av_packet_move_ref(pkt, q)
                av_packet_free(&q)
                r = 0
            } else {
                r = av_read_frame(fmt, pkt)
            }
            readError = r
            if r < 0 {
                // 被中断或网络错误: 不冲解码器, 之后还会接着读 (或跳转)
                if r != AVERROR_EOF_ { return nil }
                // 文件结束: 冲出软件解码器里缓存的帧
                if let sw = swDecoder, !swDrained {
                    swDrained = true
                    pendingVideo = sw.decode(nil, skipUntil: skipUntil)
                    if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                }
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
            if let sw = swDecoder {
                pendingVideo = sw.decode(pkt, skipUntil: skipUntil)
                if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                continue
            }
            if let sb = makeVideoSample() { return .video(sb) }
        }
    }

    // MARK: Annex-B

    /// 找出 Annex-B 码流里每个 NAL 的 (起点, 长度), 不含起始码
    static func annexBNALs(_ p: UnsafePointer<UInt8>, _ n: Int) -> [(Int, Int)] {
        var starts: [(Int, Int)] = []   // (NAL 起点, 起始码起点)
        var i = 0
        while i + 3 <= n {
            if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                let sc = (i > 0 && p[i - 1] == 0) ? i - 1 : i
                starts.append((i + 3, sc))
                i += 3
            } else {
                i += 1
            }
        }
        var out: [(Int, Int)] = []
        for (k, s) in starts.enumerated() {
            var end = k + 1 < starts.count ? starts[k + 1].1 : n
            while end > s.0 && p[end - 1] == 0 { end -= 1 }   // 去掉尾随的 0
            if end > s.0 { out.append((s.0, end - s.0)) }
        }
        return out
    }

    static func annexBToLengthPrefixed(_ p: UnsafePointer<UInt8>, _ n: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(n + 16)
        for (o, l) in annexBNALs(p, n) {
            out.append(contentsOf: [UInt8(l >> 24 & 0xff), UInt8(l >> 16 & 0xff), UInt8(l >> 8 & 0xff), UInt8(l & 0xff)])
            out.append(contentsOf: UnsafeBufferPointer(start: p + o, count: l))
        }
        return out
    }

    /// 用 Annex-B extradata 里的参数集建格式描述, 再合并色彩/HDR 扩展
    /// atoms: extra sample description boxes (dvcC / dvvC) added next to the hvcC / avcC the system builds;
    /// codecType: replaces the system's default tag (hvc1), e.g. dvh1 for Dolby Vision Profile 5
    static func formatFromParameterSets(_ extradata: Data, hevc: Bool, extra: [String: Any], atoms: [String: Any] = [:],
                                        codecType: CMVideoCodecType? = nil) throws -> CMVideoFormatDescription {
        let bytes = [UInt8](extradata)
        var sets: [[UInt8]] = []
        bytes.withUnsafeBufferPointer { bp in
            for (o, l) in annexBNALs(bp.baseAddress!, bp.count) {
                let t = hevc ? Int((bp[o] >> 1) & 0x3f) : Int(bp[o] & 0x1f)
                let wanted = hevc ? [32, 33, 34] : [7, 8]
                if wanted.contains(t) { sets.append(Array(bp[o..<(o + l)])) }
            }
        }
        // HEVC 需要 VPS/SPS/PPS 各至少一个, H.264 需要 SPS/PPS
        guard sets.count >= (hevc ? 3 : 2) else { throw DemuxError.unsupported(String(localized: "码流里找不到完整的参数集")) }
        var fd: CMVideoFormatDescription?
        let status: OSStatus = withPointers(sets) { ptrs, sizes in
            hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                       allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                       parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
                 : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                       allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                       parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        }
        guard status == noErr, let base = fd else { throw DemuxError.unsupported(String(localized: "参数集无效 (\(status))")) }
        // 合并色彩/HDR 扩展, 重建一次
        var ext = (CMFormatDescriptionGetExtensions(base) as? [String: Any]) ?? [:]
        for (k, v) in extra { ext[k] = v }
        if !atoms.isEmpty {
            let key = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String
            var all = (ext[key] as? [String: Any]) ?? [:]
            for (k, v) in atoms { all[k] = v }
            ext[key] = all
        }
        let dims = CMVideoFormatDescriptionGetDimensions(base)
        var out: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codecType ?? CMFormatDescriptionGetMediaSubType(base),
                                       width: dims.width, height: dims.height, extensions: ext as CFDictionary,
                                       formatDescriptionOut: &out)
        return out ?? base
    }

    private static func withPointers<R>(_ sets: [[UInt8]], _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R) -> R {
        let bufs = sets.map { s -> UnsafeMutablePointer<UInt8> in
            let b = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
            b.initialize(from: s, count: s.count)
            return b
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }
        let sizes = sets.map { $0.count }
        return ptrs.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!) } }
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
        guard let formatDescription else { return nil }
        var converted: [UInt8]?
        if annexB { converted = Self.annexBToLengthPrefixed(pkt.pointee.data, Int(pkt.pointee.size)) }
        if p7Convert {
            if let c = converted {
                converted = c.withUnsafeBufferPointer { convertP7($0.baseAddress!, c.count) }
            } else {
                converted = convertP7(pkt.pointee.data, Int(pkt.pointee.size))
            }
        }
        let size = converted?.count ?? Int(pkt.pointee.size)
        if keepRPUs {
            let t = pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts
            let found = converted.map { c in c.withUnsafeBufferPointer { RPULog.rpuNALs($0.baseAddress!, c.count, lengthSize: 4) } }
                ?? RPULog.rpuNALs(pkt.pointee.data, size, lengthSize: nalLenSize)
            if let nal = found { rpuLog.add(nal, at: cmTime(t).seconds) }
        }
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
