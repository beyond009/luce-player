// FFmpeg demuxing + building a video format description the system understands (CMVideoFormatDescription).
// Demux only, no decoding: compressed data goes to the system as it is; VideoToolbox decodes it in hardware and handles HDR / Dolby Vision.

import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Force software decoding for every format (testing, command line --sw)
var forceSoftwareDecode = false
/// Settings → Playback → hardware decoding; off sends every video to FFmpeg (for checking or working around the system decoder)
var hardwareDecodeEnabled = true

let AV_NOPTS: Int64 = Int64.min

struct DoViConfig {
    var profile: Int
    var level: Int
    var rpu: Bool
    var el: Bool
    var bl: Bool
    var compat: Int
    var mdCompression: Int

    /// dvcC / dvvC box contents (24 bytes, see Dolby Vision Streams Within the ISO Base Media File Format)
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

    /// The Dolby Vision level for a picture size and frame rate (the lowest whose maximum pixel rate covers it), for
    /// streams that do not state one (UHD Blu-ray carries no DOVI descriptor)
    static func level(width: Int, height: Int, fps: Double) -> Int {
        let maxRates: [Double] = [22_118_400, 27_648_000, 49_766_400, 62_208_000, 124_416_000, 199_065_600, 248_832_000,
                                  398_131_200, 497_664_000, 995_328_000, 1_990_656_000, 3_981_312_000, 7_962_624_000]
        let rate = Double(width * height) * max(fps, 1) / 1.01   // 23.976 / 29.97 fall under the 24 / 30 levels
        return (maxRates.firstIndex { rate <= $0 } ?? maxRates.count - 1) + 1
    }

    var boxName: String { profile <= 7 ? "dvcC" : "dvvC" }
    var label: String { "P\(profile).\(compat)" + (el ? " +EL" : "") }
}

struct StreamInfo {
    var codec: String          // hevc / av1
    var tag: String            // Tag given to the system: hvc1 / dvh1 / av01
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
    var decoder: String = ""   // System hardware decoding / FFmpeg software decoding  // e.g. "P7 → 8.1 in real time"
    /// Pixel aspect ratio (non-square pixels: DVD anamorphic 32:27, HDV 1440×1080 4:3…), 1 = square
    var sar: Double = 1
    /// Counter-clockwise rotation for display (portrait phone video: -90 = 90° clockwise); only 0 / ±90 / 180
    var rotation: Int = 0
    /// Display size after pixel aspect ratio and rotation
    var displaySize: CGSize {
        let w = Double(width) * sar, h = Double(height)
        return rotation % 180 != 0 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
}

extension DemuxError {
    /// For an alert whose title already names the file: only why it failed
    /// ("Can't open: Film.iso\nNo Blu-ray…" → "No Blu-ray…"); text without the name comes back unchanged
    static func reason(_ text: String, _ url: URL) -> String {
        for n in [url.lastPathComponent, NetSource.displayString(url), NetSource.title(url)] where !n.isEmpty {
            if let r = text.range(of: n + "\n") {
                let rest = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { return rest }
            }
        }
        return text
    }
}

enum DemuxError: Error, CustomStringConvertible {
    case open(String), noVideo, unsupported(String), cancelled
    /// A disc image that holds no Blu-ray (a DVD, software or data disc); the library leaves these out
    case notVideoDisc(String)
    var description: String {
        switch self {
        case .open(let s), .notVideoDisc(let s): return String(localized: "打不开: \(s)")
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
    var end: Double = 0
}

struct Track {
    var index: Int32
    var codec: String
    var language: String
    var title: String
    var channels: Int
    var isDefault: Bool
    /// Bitmap subtitle (PGS / VobSub / DVB): cannot be the second subtitle
    var isBitmap = false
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
    /// Second subtitle (text subtitles only; shown above the main one). nil when off
    private(set) var subtitle2: SubtitleDecoder?
    private(set) var audioTracks: [Track] = []
    private(set) var subtitleTracks: [Track] = []
    private(set) var chapters: [Chapter] = []
    /// Fonts attached to the MKV (for ASS subtitles)
    private(set) var fonts: [(name: String, data: Data)] = []
    /// When off, AC3/EAC3 are decoded to PCM too (needed for playback speed changes; compressed audio cannot change speed)
    var preferPassthrough = true
    /// Address given to FFmpeg: a path for local files, the URL string for network sources
    /// (for a Blu-ray folder: the main title's clip, or an ffconcat list of its clips)
    private let path: String
    /// FFmpeg input format to force ("concat" for multi-clip Blu-ray titles); nil = probe
    private let inputFormat: String?
    /// The Blu-ray main title when a disc folder was opened (BluRay.swift)
    let disc: BluRay.Title?
    /// Keeps a mounted disc image (.iso) mounted while this demuxer is open
    private let imageHold: DiscImage.Hold?
    /// Network source (http/https/rtsp…, or a network disk mounted on this Mac): reads block and can fail, so a larger buffer is needed
    let isNetwork: Bool
    /// Remote address (not a mounted network disk)
    let isRemoteURL: Bool
    let interrupt: IOInterrupt
    /// Last av_read_frame result (readPacket returns nil when < 0): tells end of file, interruption and network errors apart
    private(set) var readError: Int32 = 0
    /// Reached the "end" with fewer bytes read than the file size: the connection dropped; playback did not really finish
    var endedEarly: Bool {
        guard let pb = fmt?.pointee.pb else { return false }
        let size = avio_size(pb)
        return size > 0 && avio_tell(pb) < size - (1 << 20)
    }
    /// Bytes read from the input so far (for the download speed)
    var bytesRead: Int64 { fmt?.pointee.pb?.pointee.bytes_read ?? 0 }
    private var pendingSubs: [SubEvent] = []
    /// After a seek, video frames before this time are decoded but not shown, and audio is dropped
    var skipUntil: CMTime = .invalid
    /// P7 → 8.1 conversion in real time
    private var p7Convert = false
    private var nalLenSize = 4
    private(set) var rpuConverted = 0
    private(set) var rpuFailed = 0
    /// Dolby Vision P5: each frame's RPU, kept so stills can be converted to RGB (see DoviMapper)
    let rpuLog = RPULog()
    private var keepRPUs = false
    /// UHD Blu-ray Dolby Vision (P7 in two PIDs): the enhancement layer is its own stream. Its RPUs are converted to 8.1
    /// and appended to the base layer's frames with the same presentation time; the rest of the enhancement layer is dropped.
    private var elIndex: Int32 = -1
    private var elTimeBase = AVRational(num: 1, den: 90000)
    /// NAL length prefix size of the enhancement layer's packets; 0 = Annex-B (TS / M2TS)
    private var elLengthSize = 0
    /// Converted RPU NALs waiting for their base-layer frame, by presentation time in the base layer's time base
    private var elRPUs: [(pts: Int64, nal: [UInt8])] = []
    /// Base-layer packets waiting for their RPU (the two layers are interleaved, so either can come first)
    private var heldBL: [UnsafeMutablePointer<AVPacket>] = []
    /// Decode time of the last enhancement-layer packet (base layer's time base); a frame presented before it has had its RPU go by
    private var elLastDTS = Int64.min
    /// Base-layer frames sent without an RPU (none matched)
    private(set) var rpuMissing = 0
    /// Base-layer frames whose own RPU went by before reading started (the keyframe a seek lands on), given the nearest later one
    private(set) var rpuBorrowed = 0
    let timeBase: AVRational
    /// Hardware path: the format description given to the system; nil on the software path
    let formatDescription: CMVideoFormatDescription?
    /// The bitstream is Annex-B (start-code delimited, e.g. TS/M2TS) and must be converted to length prefixes for the system
    private var annexB = false
    private var swDecoder: SoftwareVideoDecoder?
    private var pendingVideo: [CMSampleBuffer] = []
    private var swDrained = false
    private(set) var info: StreamInfo
    /// Audio-only file (mp3 / flac…, or audio with only cover art): no video track, streamIndex = -1
    private(set) var audioOnly = false
    /// Cover art (a picture inside an audio file, raw JPEG/PNG data)
    private(set) var coverArt: Data?
    /// Time of the first video frame (seconds, 0 when unknown). TS / M2TS often do not start at 0; used to align the frame grid when stepping frames
    private(set) var videoStart: Double = 0
    /// File metadata (title / artist / album …, lower-case keys) for the system's Now Playing
    private(set) var tags: [String: String] = [:]

    /// The container and every stream as FFmpeg sees them, one line each, for "Copy Diagnostics". Built at open, so it
    /// can be read from the main thread while the demux thread runs.
    private(set) var streamSummary: [String] = []

    private static func describeStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [String] {
        func name(_ p: UnsafePointer<CChar>?) -> String? { p.map { String(cString: $0) } }
        let fmtName = name(ctx.pointee.iformat?.pointee.name) ?? "?"
        let dur = ctx.pointee.duration > 0 ? String(format: "%.0f s", Double(ctx.pointee.duration) / Double(AV_TIME_BASE)) : "?"
        let rate = ctx.pointee.bit_rate > 0 ? "\(ctx.pointee.bit_rate / 1000) kb/s" : "?"
        var lines = ["container \(fmtName), \(dur), \(rate), \(ctx.pointee.nb_streams) streams, \(ctx.pointee.nb_chapters) chapters"]
        for k in 0..<Int(ctx.pointee.nb_streams) {
            guard let st = ctx.pointee.streams[k], let par = st.pointee.codecpar else { continue }
            let p = par.pointee
            var f = ["#\(k)", name(av_get_media_type_string(p.codec_type)) ?? "?", String(cString: avcodec_get_name(p.codec_id))]
            if let prof = name(avcodec_profile_name(p.codec_id, p.profile)) { f.append(prof) }
            if p.codec_tag != 0 {   // FFmpeg tags are little-endian: the first character is the low byte
                let chars = (0..<4).map { UInt8((p.codec_tag >> ($0 * 8)) & 0xff) }
                if chars.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) { f.append("tag " + String(decoding: chars, as: UTF8.self)) }
            }
            switch p.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                f.append("\(p.width)x\(p.height)")
                if let pix = name(av_get_pix_fmt_name(AVPixelFormat(rawValue: p.format))) { f.append(pix) }
                if p.sample_aspect_ratio.num > 0 && p.sample_aspect_ratio.num != p.sample_aspect_ratio.den {
                    f.append("SAR \(p.sample_aspect_ratio.num):\(p.sample_aspect_ratio.den)")
                }
                let fr = st.pointee.avg_frame_rate
                if fr.num > 0 && fr.den > 0 { f.append(String(format: "%.3g fps", Double(fr.num) / Double(fr.den))) }
                f.append([name(av_color_range_name(p.color_range)), name(av_color_space_name(p.color_space)),
                          name(av_color_primaries_name(p.color_primaries)), name(av_color_transfer_name(p.color_trc))]
                    .map { $0 ?? "?" }.joined(separator: "/"))
                if p.field_order != AV_FIELD_PROGRESSIVE && p.field_order != AV_FIELD_UNKNOWN { f.append("interlaced") }
                var sd = [String]()
                for j in 0..<Int(p.nb_coded_side_data) {
                    if let n = name(av_packet_side_data_name(p.coded_side_data[j].type)) { sd.append(n) }
                }
                if !sd.isEmpty { f.append("side data: " + sd.joined(separator: ", ")) }
                if st.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { f.append("cover art") }
            case AVMEDIA_TYPE_AUDIO:
                f.append("\(p.sample_rate) Hz, \(p.ch_layout.nb_channels) ch")
            default:
                break
            }
            if p.extradata_size > 0 { f.append("extradata \(p.extradata_size) B") }
            if let lang = av_dict_get(st.pointee.metadata, "language", nil, 0).flatMap({ name($0.pointee.value) }) { f.append(lang) }
            if st.pointee.disposition & AV_DISPOSITION_DEFAULT != 0 { f.append("default") }
            lines.append(f.joined(separator: ", "))
        }
        return lines
    }

    /// True when the video goes to the system decoder (compressed samples); false for FFmpeg software decoding or audio-only
    var usesSystemDecoder: Bool { formatDescription != nil }
    /// Frames from the renderer or decoder are still IPT and need DoviMapper (screenshots, covers).
    /// Not on the software path: its P5 frames are already converted to HDR10.
    var stillsNeedP5Conversion: Bool { info.dovi?.profile == 5 && usesSystemDecoder }

    convenience init(path: String, tagOverride: String? = nil) throws {
        try self.init(url: URL(fileURLWithPath: path), tagOverride: tagOverride)
    }

    /// url: a local file or a network address (http/https/rtsp/rtmp/ftp…). Opening over the network can take seconds; call on a background thread.
    /// Setting interrupt.abort to true while opening cancels at once.
    /// tagOverride: force a tag (hvc1 / dvh1), for comparison experiments
    /// softwareVideo: decode video with FFmpeg even when the system could take it (fallback after the system decoder failed on this file)
    init(url: URL, interrupt: IOInterrupt = IOInterrupt(), tagOverride: String? = nil, softwareVideo: Bool = false) throws {
        self.interrupt = interrupt
        isRemoteURL = !url.isFileURL
        let name = url.isFileURL ? url.lastPathComponent : NetSource.displayString(url)
        // A disc image: mount it, then open the Blu-ray inside like a BDMV folder
        var hold: DiscImage.Hold?
        var source = url
        if DiscImage.isImage(url) {
            do {
                source = try DiscImage.acquire(url, cancelled: { interrupt.abort })
                hold = DiscImage.Hold(url)
            } catch let f as DiscImage.Failure {
                switch f {
                case .cancelled: throw DemuxError.cancelled
                case .dvd, .notVideo: throw DemuxError.notVideoDisc("\(name)\n\(f)")
                case .mount: throw DemuxError.open("\(name)\n\(f)")
                }
            }
        }
        imageHold = hold
        if source.isFileURL, let root = BluRay.discRoot(for: source) {
            guard let t = BluRay.mainTitle(root) else {
                throw DemuxError.open("\(name)\n" + String(localized: "没有找到可以播放的正片"))
            }
            let input = BluRay.input(for: t)
            disc = t; path = input.path; inputFormat = input.format
        } else {
            var isDir: ObjCBool = false
            if url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                throw DemuxError.open("\(name)\n" + String(localized: "这个文件夹不是蓝光原盘 (BDMV)"))
            }
            disc = nil; path = url.isFileURL ? url.path : url.absoluteString; inputFormat = nil
        }
        isNetwork = isRemoteURL || NetSource.isOnNetworkVolume(url)
        var ctx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        ctx?.pointee.interrupt_callback = interrupt.callback
        var opts: OpaquePointer?
        if isRemoteURL { NetSource.ffmpegOptions(for: url).forEach { av_dict_set(&opts, $0.key, $0.value, 0) } }
        defer { av_dict_free(&opts) }
        // Opening and probing take at most 20 seconds (so an unresponsive server does not wait forever)
        interrupt.setDeadline(isRemoteURL ? 20 : nil)
        defer { interrupt.setDeadline(nil) }
        // http: try once without auto-reconnect first. With reconnect, a wrong address or a refused connection is retried for over ten seconds before failing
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
        if inputFormat == "concat" { av_dict_set(&opts, "safe", "0", 0) }   // the list holds absolute paths
        let r = avformat_open_input(&ctx, path, inputFormat.flatMap { av_find_input_format($0) }, &opts)
        guard r == 0, let ctx else {   // On failure FFmpeg has already freed ctx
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
        // Cover art: an attached-picture "video stream" is not played as video
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let s = ctx.pointee.streams[k]!.pointee
            if s.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, s.attached_pic.size > 0, coverArt == nil {
                coverArt = Data(bytes: s.attached_pic.data, count: Int(s.attached_pic.size))
            }
        }
        var idx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        if idx >= 0, ctx.pointee.streams[Int(idx)]!.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { idx = -1 }
        // Packets read during setup (enhancement-layer check, HDR metadata, in-band parameter sets); played from the replay queue
        var preread: [UnsafeMutablePointer<AVPacket>] = []
        // Dolby Vision P7 in two streams (UHD Blu-ray): the picture is the base layer, whichever stream FFmpeg ranks first
        let dualLayer = idx >= 0 ? Self.findEnhancementLayer(ctx, preread: &preread) : nil
        if let dualLayer { idx = dualLayer.base }
        guard idx >= 0, let st = ctx.pointee.streams[Int(idx)] else {
            // No video: play as audio-only if there is an audio track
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
        let packet: UnsafeMutablePointer<AVPacket> = av_packet_alloc()
        pkt = packet

        // Dolby Vision configuration record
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

        // Choosing the path: what the system can decode in hardware goes there; the rest is decoded in software by FFmpeg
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
                // P7 (UHD Blu-ray dual layer): the enhancement layer is dropped, each frame's RPU is converted to 8.1 with libdovi, and the system handles it as 8.1
                p7Convert = true
                dovi = DoViConfig(profile: 8, level: d.level, rpu: true, el: false, bl: true, compat: 1, mdCompression: 0)
            }
            // P5 has no compatible base layer and needs dvh1, otherwise the system decodes it as plain SDR (see docs/comparison.md)
            tag = (dovi?.profile == 5) ? "dvh1" : "hvc1"
        case AV_CODEC_ID_H264:
            codec = "h264"
            // High 10 / 4:2:2 / 4:4:4 (profile >= 110) cannot be decoded in hardware by the system.
            // The profile carries flag bits (Constrained = 1<<9, Intra = 1<<11), e.g. Constrained Baseline = 66|512 = 578; strip them before comparing
            let baseProfile = par.profile & ~Int32((1 << 9) | (1 << 11))
            native = (isLengthPrefixed || isAnnexB) && baseProfile < 110
            atomName = isLengthPrefixed ? "avcC" : nil
            tag = "avc1"
        case AV_CODEC_ID_AV1:
            codec = "av1"
            // M3 and later decode AV1 in hardware; M1/M2 use software (dav1d)
            native = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) && !extradata.isEmpty
            atomName = "av1C"
            tag = "av01"
        case AV_CODEC_ID_PRORES:
            codec = "prores"
            // Every ProRes frame carries its own header, so the sample entry needs only the four-character code.
            // The system decodes it on the ProRes engine (M1 Pro/Max and later) or with Apple's own software decoder
            if let t = Self.proResTag(codecTag: par.codec_tag, profile: par.profile) {
                tag = t
                native = true
            }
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
        if forceSoftwareDecode || softwareVideo || !hardwareDecodeEnabled { native = false }
        // UHD Blu-ray: Dolby Vision P7 whose enhancement layer is a separate stream. The base layer carries no
        // configuration; take each frame's RPU from the enhancement layer and play as 8.1, like single-track P7 above.
        // The software path plays the HDR10 base layer, as it does for single-track P7.
        if native && codec == "hevc" && dovi == nil, let el = dualLayer {
            elIndex = el.index
            elTimeBase = ctx.pointee.streams[Int(el.index)]!.pointee.time_base
            elLengthSize = el.lengthSize
            let fr = st.pointee.avg_frame_rate.num > 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
            dovi = DoViConfig(profile: 8, level: el.level ?? DoViConfig.level(width: Int(par.width), height: Int(par.height),
                                                                                fps: fr.den > 0 ? av_q2d(fr) : 24),
                              rpu: true, el: false, bl: true, compat: 1, mdCompression: 0)
        }
        // Software decoding keeps the Dolby Vision configuration only for P5 (converted on the GPU); other profiles play their HDR10 base layer
        let softwareP5 = !native && codec == "hevc" && dovi?.profile == 5
        if !native { if !softwareP5 { dovi = nil }; p7Convert = false }
        if let t = tagOverride { tag = t }
        keepRPUs = native && dovi?.profile == 5

        var ext: [String: Any] = [:]

        // Colour information (P5's base layer is IPTPQc2: not written, left to the system to handle as DV)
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
            // Video with no colour information is treated as SDR: BT.709 for HD, BT.601 (NTSC/PAL primaries) for SD
            // Otherwise the system shows it in the display's wide gamut and colours look oversaturated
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

        // Static HDR metadata (ST 2086 / CLL), in the mdcv / clli box layout, big-endian
        var hasMDCV = false, hasCLL = false
        if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA) {
            let m = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
            if m.has_primaries != 0 && m.has_luminance != 0 && av_q2d(m.max_luminance) > 0 {
                var d = Data()
                func u16(_ v: Int) { d.append(UInt8((v >> 8) & 0xff)); d.append(UInt8(v & 0xff)) }
                func u32(_ v: Int) { for s in [24, 16, 8, 0] { d.append(UInt8((v >> s) & 0xff)) } }
                func q(_ r: AVRational, _ scale: Double) -> Int { Int((av_q2d(r) * scale).rounded()) }
                let p = m.display_primaries  // FFmpeg order R,G,B; box order G,B,R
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
        var hdrFromBitstream = false
        if (transfer == "PQ" || transfer == "HLG") && (!hasMDCV || !hasCLL) && ["hevc", "h264", "av1"].contains(codec) {
            let lengthSize: Int
            switch codec {
            case "hevc": lengthSize = isAnnexB ? 0 : (extradata.count > 21 ? Int(extradata[21] & 3) + 1 : 4)
            case "h264": lengthSize = isAnnexB ? 0 : (extradata.count > 4 ? Int(extradata[4] & 3) + 1 : 4)
            default: lengthSize = 0
            }
            var first = preread.first { $0.pointee.stream_index == idx }
            while first == nil, preread.count < 500, let p = av_packet_alloc() {
                if av_read_frame(ctx, p) < 0 { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); break }
                preread.append(p)
                if p.pointee.stream_index == idx { first = p }
            }
            if let p = first {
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
            }
        }
        // MKV/MP4 that keep the parameter sets in-band (hev1/avc3 style): the hvcC/avcC is only a header with no VPS/SPS/PPS,
        // and a format description built from it makes the system decoder fail on every frame. Take them from the first video packet.
        let inBandSets: Bool = {
            guard native, isLengthPrefixed else { return false }
            if codec == "hevc" { return extradata.count < 23 || extradata[22] == 0 }
            if codec == "h264" { return extradata.count < 6 || extradata[5] & 0x1f == 0 }
            return false
        }()
        // NAL length prefix size from the hvcC / avcC header; 4 when the header is too short to say (truncated files)
        let boxLengthSize = codec == "hevc" ? (extradata.count > 21 ? Int(extradata[21] & 3) + 1 : 4)
                                            : (extradata.count > 4 ? Int(extradata[4] & 3) + 1 : 4)
        var inBandAnnexB: Data?
        if inBandSets {
            let lengthSize = boxLengthSize
            var first = preread.first { $0.pointee.stream_index == idx }
            while first == nil, preread.count < 500, let p = av_packet_alloc() {
                if av_read_frame(ctx, p) < 0 { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); break }
                preread.append(p)
                if p.pointee.stream_index == idx { first = p }
            }
            if let p = first, p.pointee.size > 0, let data = p.pointee.data {
                inBandAnnexB = Self.lengthPrefixedToAnnexB(data, Int(p.pointee.size), lengthSize: lengthSize)
            }
        }
        replay = preread
        // A throw from here on happens before every property is set, so deinit does not run: close what is open
        func abandon(_ e: Error) -> Error {
            for p in preread { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
            var q: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&q)
            var c: UnsafeMutablePointer<AVFormatContext>? = ctx; avformat_close_input(&c)
            return e
        }

        var decoderLabel = String(localized: "系统硬件解码")
        if native {
            var fd: CMVideoFormatDescription?
            if isAnnexB || inBandSets {
                // Annex-B: the format description is built from the parameter sets (VPS/SPS/PPS) in the bitstream; packet data is then converted to 4-byte length prefixes.
                // In-band sets: the same, from the first packet; the packets stay length-prefixed
                annexB = isAnnexB
                nalLenSize = isAnnexB ? 4 : boxLengthSize
                // Dolby Vision in TS/M2TS: the configuration box and the dvh1 tag (Profile 5) must be carried over too,
                // or the system plays it as plain HDR10 (P8, converted P7) or with wrong colours (P5)
                var dvAtoms: [String: Any] = [:]
                if let d = dovi, codec == "hevc" { dvAtoms[d.boxName] = d.boxPayload }
                let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                do {
                    fd = try Self.formatFromParameterSets(isAnnexB ? extradata : (inBandAnnexB ?? Data()), hevc: codec == "hevc",
                                                          extra: ext, atoms: dvAtoms, codecType: codec == "hevc" ? code : nil,
                                                          nalUnitHeaderLength: nalLenSize)
                } catch {
                    // In-band sets not in the first packet: fall through to the container's box; the engine's decode-failure path hands it to software
                    if isAnnexB { throw abandon(error) }
                }
            }
            if fd == nil {
                if codec == "hevc" && extradata.count > 21 { nalLenSize = Int(extradata[21] & 3) + 1 }
                if codec == "h264" && extradata.count > 4 { nalLenSize = Int(extradata[4] & 3) + 1 }
                var atoms: [String: Any] = [:]
                if let atomName { atoms[atomName] = extradata }
                if let d = dovi, codec == "hevc" { atoms[d.boxName] = d.boxPayload }
                if !atoms.isEmpty { ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms }
                let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let err = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: code,
                                                         width: par.width, height: par.height,
                                                         extensions: ext as CFDictionary, formatDescriptionOut: &fd)
                guard err == noErr else { throw abandon(DemuxError.unsupported(String(localized: "CMVideoFormatDescriptionCreate 失败 \(err)"))) }
            }
            formatDescription = fd
            if codec == "prores", let fd, !VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(fd)) {
                decoderLabel = String(localized: "系统解码")   // no ProRes engine on this chip: Apple's software decoder
            }
        } else {
            // Software decoding: colour/HDR information is attached to each frame
            let keys: [CFString] = [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                                    kCVImageBufferYCbCrMatrixKey, kCVImageBufferMasteringDisplayColorVolumeKey,
                                    kCVImageBufferContentLightLevelInfoKey]
            var att: [String: Any] = [:]
            for k in keys { if let v = ext[k as String] { att[k as String] = v } }
            guard let sw = SoftwareVideoDecoder(stream: st, attachments: att,
                                                deinterlace: deinterlaceEnabled && (interlaced || maybeInterlaced),
                                                doviP5: softwareP5) else {
                throw abandon(DemuxError.unsupported(String(localized: "找不到 \(codec) 解码器")))
            }
            swDecoder = sw
            formatDescription = nil
            tag = "-"
            decoderLabel = String(localized: "FFmpeg 软件解码 (\(sw.decoderName))")
            if sw.deinterlacing { decoderLabel += " · " + String(localized: "去隔行 (bwdif)") }
            if softwareP5 {
                decoderLabel += " · " + (sw.convertsDolbyVision ? String(localized: "杜比视界 → HDR10 (GPU)")
                                                                : String(localized: "杜比视界无法转换，颜色不正确"))
                transfer = "IPTPQc2 → PQ"
            }
        }

        let fr = st.pointee.avg_frame_rate.num > 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
        let dur = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0
        info = StreamInfo(codec: codec, tag: tag, width: Int(par.width), height: Int(par.height),
                          fps: fr.den > 0 ? av_q2d(fr) : 0, dovi: dovi, transfer: transfer,
                          hasMDCV: hasMDCV, hasCLL: hasCLL, duration: dur,
                          doviNote: p7Convert || elIndex >= 0 ? String(localized: "源文件 P7 双层 → 实时转为 8.1") : "",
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

    /// The ProRes sample entry code: the file's own tag (MOV, and MKV which keeps it), else the one for the profile.
    /// ProRes RAW and unknown tags return nil and stay with FFmpeg
    static func proResTag(codecTag: UInt32, profile: Int32) -> String? {
        let known = ["apco", "apcs", "apcn", "apch", "ap4h", "ap4x"]
        // FFmpeg keeps the tag little-endian: the first character in the low byte
        let fromTag = String(bytes: (0..<4).map { UInt8((codecTag >> (8 * $0)) & 0xff) }, encoding: .ascii) ?? ""
        if known.contains(fromTag) { return fromTag }
        return codecTag == 0 && known.indices.contains(Int(profile)) ? known[Int(profile)] : nil
    }

    /// Audio tracks / subtitle tracks / fonts / chapters, and the default audio and subtitle choice (shared by video and audio-only)
    /// Blu-ray: M2TS has no language tags; take them from the playlist's stream table, by PID,
    /// or by position among the audio / subtitle streams when the PIDs do not match
    private func discLanguage(stream s: AVStream) -> String {
        let type = s.codecpar.pointee.codec_type
        guard let info = disc?.info else { return "" }
        if let l = info.languages[Int(s.id)] { return l }
        guard let ctx = fmt else { return "" }
        var n = 0
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let st = ctx.pointee.streams[k]!
            if st.pointee.index == s.index { break }
            if st.pointee.codecpar.pointee.codec_type == type { n += 1 }
        }
        let pids = type == AVMEDIA_TYPE_AUDIO ? info.audioPIDs : type == AVMEDIA_TYPE_SUBTITLE ? info.subtitlePIDs : []
        return n < pids.count ? info.languages[pids[n]] ?? "" : ""
    }

    /// The best match for the preferred languages (on a tie the default track wins, then track order)
    private static func preferred(_ tracks: [Track], _ langID: String) -> Track? {
        guard let lang = TrackLanguage.find(langID) else { return nil }
        let scored = tracks.map { ($0, lang.score(language: $0.language, title: $0.title)) }.filter { $0.1 > 0 }
        return scored.max { a, b in a.1 != b.1 ? a.1 < b.1 : (!a.0.isDefault && b.0.isDefault) }?.0
    }

    private func finishSetup(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        streamSummary = Self.describeStreams(ctx)
        // Metadata: the container first (MP3 ID3); for audio-only files, what is missing is filled from the audio stream (MKV / MP4 / FLAC sometimes write it only there).
        // Video files do not read the stream's: its title is the track name (e.g. "DTS-HD MA 5.1"), not the film's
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
        // Audio and subtitle track lists
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let s = ctx.pointee.streams[k]!.pointee
            let p = s.codecpar.pointee
            func tag(_ key: String) -> String {
                av_dict_get(s.metadata, key, nil, 0).map { String(cString: $0.pointee.value) } ?? ""
            }
            var t = Track(index: Int32(k), codec: String(cString: avcodec_get_name(p.codec_id)),
                          language: tag("language").isEmpty ? discLanguage(stream: s) : tag("language"), title: tag("title"),
                          channels: p.codec_type == AVMEDIA_TYPE_AUDIO ? Int(p.ch_layout.nb_channels) : 0,
                          isDefault: s.disposition & AV_DISPOSITION_DEFAULT != 0)
            if p.codec_type == AVMEDIA_TYPE_SUBTITLE, let desc = avcodec_descriptor_get(p.codec_id) {
                t.isBitmap = desc.pointee.props & AV_CODEC_PROP_BITMAP_SUB != 0
            }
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

        // Chapters
        for k in 0..<Int(ctx.pointee.nb_chapters) {
            guard let c = ctx.pointee.chapters[k]?.pointee else { continue }
            let title = av_dict_get(c.metadata, "title", nil, 0).map { String(cString: $0.pointee.value) } ?? String(localized: "第 \(k + 1) 章")
            let tb = av_q2d(c.time_base)
            let start = max(0, Double(c.start) * tb)
            let end = c.end > c.start ? Double(c.end) * tb : 0
            chapters.append(Chapter(title: title, start: start, end: end))
        }

        // Audio: the preferred language from settings, otherwise the track marked default, otherwise the first
        if let t = Self.preferred(audioTracks, Prefs.preferredAudioLanguage)
            ?? audioTracks.first(where: { $0.isDefault }) ?? audioTracks.first { selectAudio(t.index) }
        // Subtitles: off if settings say "Off"; otherwise the preferred language, the default track, the first
        if Prefs.preferredSubtitleLanguage == "off" {
            selectSubtitle(-1)
        } else if let t = Self.preferred(subtitleTracks, Prefs.preferredSubtitleLanguage)
            ?? subtitleTracks.first(where: { $0.isDefault }) ?? subtitleTracks.first { selectSubtitle(t.index) }
        updateDiscard()
    }

    /// Switches audio track (index is the stream index, -1 turns it off). The caller should then seek to the current time.
    func selectAudio(_ index: Int32) {
        audio = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] {
            audio = AudioDecoder(stream: st, index: index, passthroughAllowed: preferPassthrough)
        }
        updateDiscard()
        publishSelection()
    }

    /// Switches subtitle track (-1 turns it off)
    func selectSubtitle(_ index: Int32) {
        subtitle = nil
        if index >= 0, let st = fmt?.pointee.streams[Int(index)] {
            subtitle = SubtitleDecoder(stream: st, index: index,
                                       videoSize: CGSize(width: info.width, height: info.height))
        }
        if subtitle2?.index == index { subtitle2 = nil }   // one stream cannot be both
        updateDiscard()
        publishSelection()
    }

    /// Switches the second subtitle track (-1 turns it off). Bitmap subtitles are refused: they carry their own position
    func selectSecondSubtitle(_ index: Int32) {
        subtitle2 = nil
        if index >= 0, index != subtitle?.index, let st = fmt?.pointee.streams[Int(index)] {
            let d = SubtitleDecoder(stream: st, index: index, videoSize: CGSize(width: info.width, height: info.height))
            if d?.isBitmap == false { subtitle2 = d }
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
        /// The audio track goes out compressed (AC3 / E-AC3 passthrough): no speed change or gain above 100 %
        var audioPassthrough = false
        var subtitleIndex: Int32?
        var subtitleIsASS = false
        var subtitleIsBitmap = false
        var subtitleHeader = Data()
        var subtitle2Index: Int32?
    }
    private let selectionLock = NSLock()
    private var _selection = TrackSelection()
    var selection: TrackSelection {
        selectionLock.lock(); defer { selectionLock.unlock() }
        return _selection
    }
    private func publishSelection() {
        let s = TrackSelection(audioIndex: audio?.index, audioLabel: audio?.label, audioPassthrough: audio?.passthrough ?? false,
                               subtitleIndex: subtitle?.index,
                               subtitleIsASS: subtitle?.isASS ?? false, subtitleIsBitmap: subtitle?.isBitmap ?? false,
                               subtitleHeader: subtitle?.header ?? Data(), subtitle2Index: subtitle2?.index)
        selectionLock.lock(); _selection = s; selectionLock.unlock()
    }

    /// Read only the streams in use
    private func updateDiscard() {
        guard let ctx = fmt else { return }
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let keep = Int32(k) == streamIndex || Int32(k) == elIndex || Int32(k) == audio?.index || Int32(k) == subtitle?.index
                || Int32(k) == subtitle2?.index
            ctx.pointee.streams[k]!.pointee.discard = keep ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
    }

    deinit {
        clearReplay()
        clearEnhancementLayer()
        var p: UnsafeMutablePointer<AVPacket>? = pkt
        av_packet_free(&p)
        avformat_close_input(&fmt)
    }

    private func cmTime(_ v: Int64) -> CMTime {
        v == AV_NOPTS ? .invalid : CMTime(value: v * Int64(timeBase.num), timescale: timeBase.den)
    }

    /// Seeks to t seconds (lands on the nearest keyframe before t; skipUntil then makes it exact)
    func seek(to t: Double) {
        clearEnhancementLayer()
        if streamIndex >= 0 {
            seekToKeyframe(t)
        } else {
            av_seek_frame(fmt, -1, Int64(t * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        }
        audio?.flush()
        subtitle?.flush()
        subtitle2?.flush()
        swDecoder?.flush()
        pendingVideo.removeAll()
        swDrained = false
        skipUntil = CMTime(seconds: t, preferredTimescale: 90000)
        pendingSubs = prerollSubtitles(at: t)
    }

    // MARK: Seeking to keyframes

    /// Packets read ahead after a seek but not yet handed out (readPacket uses these first)
    private var replay: [UnsafeMutablePointer<AVPacket>] = []

    private func clearReplay() {
        for p in replay { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        replay.removeAll()
    }

    /// Formats without a keyframe index (TS / M2TS / MPEG-PS) land on arbitrary frames when seeking by timestamp, and decoding from a non-keyframe gives a broken picture.
    /// After the seek, read on to the first video keyframe: if it is no later than t, start there; if it is later than t or never comes (no keyframe in that stretch),
    /// back off further and seek again (2, 4, 8… 32 seconds, finally the start of the file). Audio / subtitle packets read on the way are kept; those before t are dropped by skipUntil as usual.
    /// MKV / MP4 already land on keyframes: the first video packet is a keyframe, so only a packet or two extra is read.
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

    /// Continues after a network read error: seeks to the position already reached, t (http makes a new request with a Range).
    /// Frames up to and including t were already sent; they are decoded but not shown. Subtitles are not back-filled.
    func reconnect(at t: Double) {
        let ts = Int64(t * Double(AV_TIME_BASE))
        clearReplay()
        clearEnhancementLayer()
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

    /// A seek lands on the nearest keyframe before the target, so subtitles that started earlier but are still on screen are missed.
    /// A second file handle reads only the subtitle track, from 10 seconds before the target up to it, to recover them.
    private func prerollSubtitles(at t: Double, lookback: Double = 10) -> [SubEvent] {
        // Not for network sources: it would need a second connection and all the data of the 10 seconds before the target, which costs too much
        let decoders = [subtitle, subtitle2].compactMap { $0 }
        guard !decoders.isEmpty, !isNetwork else { return [] }
        var c: UnsafeMutablePointer<AVFormatContext>?
        var o: OpaquePointer?
        defer { av_dict_free(&o) }
        if inputFormat == "concat" { av_dict_set(&o, "safe", "0", 0) }
        guard avformat_open_input(&c, path, inputFormat.flatMap { av_find_input_format($0) }, &o) == 0, let c else { return [] }
        defer { var cc: UnsafeMutablePointer<AVFormatContext>? = c; avformat_close_input(&cc) }
        for k in 0..<Int(c.pointee.nb_streams) {
            c.pointee.streams[k]!.pointee.discard = decoders.contains { $0.index == Int32(k) } ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        av_seek_frame(c, -1, Int64(max(0, t - lookback) * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        let p = av_packet_alloc()
        defer { var pp = p; av_packet_free(&pp) }
        var events: [SubEvent] = []
        var done = Set<Int32>()   // streams that have passed t (packets are interleaved, so read until all have)
        while done.count < decoders.count, av_read_frame(c, p) >= 0 {
            defer { av_packet_unref(p) }
            guard let sd = decoders.first(where: { $0.index == p!.pointee.stream_index }) else { continue }
            let tb = c.pointee.streams[Int(sd.index)]!.pointee.time_base
            let pts = p!.pointee.pts != AV_NOPTS ? Double(p!.pointee.pts) * av_q2d(tb) : nil
            if let pts, pts > t {
                done.insert(sd.index)
                // A stream with no event after t would otherwise keep the read going to the end of the file
                if pts > t + 20 { break }
                continue
            }
            if done.contains(sd.index) { continue }
            if let ev = sd.decode(p!) { events.append(ev) }
        }
        for sd in decoders { sd.flush() }
        return events
    }

    /// Reads the next packet: video packets wrapped as CMSampleBuffer, audio packets decoded to PCM. nil when done.
    func readPacket() -> Packet? {
        if !pendingSubs.isEmpty { return .subtitle(pendingSubs.removeFirst()) }
        if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
        while true {
            let r: Int32
            if !replay.isEmpty {   // Packets read ahead during a seek
                var q: UnsafeMutablePointer<AVPacket>? = replay.removeFirst()
                av_packet_move_ref(pkt, q)
                av_packet_free(&q)
                r = 0
            } else {
                r = av_read_frame(fmt, pkt)
            }
            readError = r
            if r < 0 {
                // Interrupted or network error: do not flush the decoder; reading will continue later (or seek)
                if r != AVERROR_EOF_ { return nil }
                // End of file: base-layer frames still waiting for an RPU go out without one
                if !heldBL.isEmpty {
                    releaseBaseLayer(flush: true)
                    if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                }
                // End of file: flush the frames held in the software decoder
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
                // The output layout is known only after the first frame: the label published at selection lacked it
                if a.labelChanged { a.labelChanged = false; publishSelection() }
                if !bufs.isEmpty { return .audio(bufs) }
                continue
            }
            if let sd = subtitle, pkt.pointee.stream_index == sd.index {
                if let ev = sd.decode(pkt) { return .subtitle(ev) }
                continue
            }
            if let sd = subtitle2, pkt.pointee.stream_index == sd.index {
                if let ev = sd.decode(pkt) { return .subtitle(ev) }
                continue
            }
            if elIndex >= 0, pkt.pointee.stream_index == elIndex {
                takeEnhancementLayer(pkt)
                releaseBaseLayer()
                if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                continue
            }
            guard pkt.pointee.stream_index == streamIndex, pkt.pointee.size > 0 else { continue }
            if elIndex >= 0 {
                guard let held = av_packet_clone(pkt) else { continue }
                heldBL.append(held)
                releaseBaseLayer()
                if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                continue
            }
            if let sw = swDecoder {
                pendingVideo = sw.decode(pkt, skipUntil: skipUntil)
                if !pendingVideo.isEmpty { return .video(pendingVideo.removeFirst()) }
                continue
            }
            if let sb = makeVideoSample(pkt) { return .video(sb) }
        }
    }

    // MARK: Annex-B

    /// Finds (start, length) of each NAL in an Annex-B bitstream, start codes excluded
    static func annexBNALs(_ p: UnsafePointer<UInt8>, _ n: Int) -> [(Int, Int)] {
        var starts: [(Int, Int)] = []   // (NAL start, start-code start)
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
            while end > s.0 && p[end - 1] == 0 { end -= 1 }   // Drop trailing zeros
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

    /// Length-prefixed NAL units (as in MKV/MP4 packets) → Annex-B with 4-byte start codes; stops at a length that runs past the end
    static func lengthPrefixedToAnnexB(_ p: UnsafePointer<UInt8>, _ n: Int, lengthSize: Int) -> Data {
        var out = Data()
        var o = 0
        while o + lengthSize <= n {
            var l = 0
            for i in 0..<lengthSize { l = (l << 8) | Int(p[o + i]) }
            o += lengthSize
            guard l > 0, l <= n - o else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(p + o, count: l)
            o += l
        }
        return out
    }

    /// Builds the format description from the parameter sets in Annex-B extradata, then merges the colour/HDR extensions
    /// atoms: extra sample description boxes (dvcC / dvvC) added next to the hvcC / avcC the system builds;
    /// codecType: replaces the system's default tag (hvc1), e.g. dvh1 for Dolby Vision Profile 5
    static func formatFromParameterSets(_ extradata: Data, hevc: Bool, extra: [String: Any], atoms: [String: Any] = [:],
                                        codecType: CMVideoCodecType? = nil, nalUnitHeaderLength: Int = 4) throws -> CMVideoFormatDescription {
        let bytes = [UInt8](extradata)
        var sets: [[UInt8]] = []
        bytes.withUnsafeBufferPointer { bp in
            for (o, l) in annexBNALs(bp.baseAddress!, bp.count) {
                let t = hevc ? Int((bp[o] >> 1) & 0x3f) : Int(bp[o] & 0x1f)
                let wanted = hevc ? [32, 33, 34] : [7, 8]
                if wanted.contains(t) { sets.append(Array(bp[o..<(o + l)])) }
            }
        }
        // HEVC needs at least one each of VPS/SPS/PPS, H.264 needs SPS/PPS
        guard sets.count >= (hevc ? 3 : 2) else { throw DemuxError.unsupported(String(localized: "码流里找不到完整的参数集")) }
        var fd: CMVideoFormatDescription?
        let status: OSStatus = withPointers(sets) { ptrs, sizes in
            hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                       allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                       parameterSetSizes: sizes, nalUnitHeaderLength: Int32(nalUnitHeaderLength), extensions: nil, formatDescriptionOut: &fd)
                 : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                       allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                       parameterSetSizes: sizes, nalUnitHeaderLength: Int32(nalUnitHeaderLength), formatDescriptionOut: &fd)
        }
        guard status == noErr, let base = fd else { throw DemuxError.unsupported(String(localized: "参数集无效 (\(status))")) }
        // Merge the colour/HDR extensions and rebuild once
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

    /// P7 → 8.1: drops the enhancement layer (wrapped in NAL 63), converts the RPU (NAL 62) with libdovi, keeps the base layer as it is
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
            if type == 63 || layer != 0 { continue }          // Enhancement layer
            if type == 62 {                                   // RPU
                guard let r = convertRPU(nal, n) else { continue }
                putLen(r.count)
                out.append(contentsOf: r)
                continue
            }
            putLen(n)
            out.append(contentsOf: UnsafeBufferPointer(start: nal, count: n))
        }
        return out
    }

    /// A P7 RPU NAL (header included) converted to 8.1 by libdovi, nil (counted as failed) when it cannot be
    private func convertRPU(_ nal: UnsafePointer<UInt8>, _ n: Int) -> [UInt8]? {
        guard let rpu = dovi_parse_unspec62_nalu(nal, n) else { rpuFailed += 1; return nil }
        defer { dovi_rpu_free(rpu) }
        if dovi_rpu_get_error(rpu) != nil || dovi_convert_rpu_with_mode(rpu, 2) != 0 { rpuFailed += 1; return nil }
        guard let d = dovi_write_unspec62_nalu(rpu) else { rpuFailed += 1; return nil }
        defer { dovi_data_free(d) }
        rpuConverted += 1
        return Array(UnsafeBufferPointer(start: d.pointee.data, count: Int(d.pointee.len)))
    }

    // MARK: Enhancement layer in its own stream (UHD Blu-ray)

    /// The NALs of one packet, as (start, length) with the header included: Annex-B when lengthSize is 0
    private static func nals(_ p: UnsafePointer<UInt8>, _ n: Int, lengthSize: Int) -> [(Int, Int)] {
        if lengthSize == 0 { return annexBNALs(p, n) }
        var out: [(Int, Int)] = []
        var o = 0
        while o + lengthSize <= n {
            var l = 0
            for i in 0..<lengthSize { l = (l << 8) | Int(p[o + i]) }
            o += lengthSize
            guard l > 0, l <= n - o else { break }
            out.append((o, l))
            o += l
        }
        return out
    }

    /// The first RPU NAL (type 62) in a packet
    private static func rpuNAL(_ p: UnsafePointer<UInt8>, _ n: Int, lengthSize: Int) -> (Int, Int)? {
        nals(p, n, lengthSize: lengthSize).first { o, l in l >= 2 && (p[o] >> 1) & 0x3f == 62 }
    }

    /// Looks for a Dolby Vision P7 enhancement layer carried as its own HEVC stream, and the base layer it belongs to.
    /// UHD Blu-ray signals the pair only loosely (FFmpeg groups PID 0x1011 with 0x1015; the concat demuxer used for
    /// multi-clip discs keeps neither the group nor the PIDs), and FFmpeg may rank the 1080p enhancement layer as the best
    /// video stream. So with two or more HEVC video streams, a stream is the enhancement layer once its first packet
    /// holds an RPU that libdovi reads as Profile 7; the base layer is the largest of the others. Packets read here go to `preread`.
    private static func findEnhancementLayer(_ ctx: UnsafeMutablePointer<AVFormatContext>,
                                             preread: inout [UnsafeMutablePointer<AVPacket>])
        -> (base: Int32, index: Int32, lengthSize: Int, level: Int?)? {
        var candidates: [Int32: (lengthSize: Int, level: Int?)] = [:]
        var area: [Int32: Int] = [:]
        for k in 0..<Int(ctx.pointee.nb_streams) {
            let s = ctx.pointee.streams[k]!.pointee
            let p = s.codecpar.pointee
            guard p.codec_type == AVMEDIA_TYPE_VIDEO, p.codec_id == AV_CODEC_ID_HEVC,
                  s.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { continue }
            let ex = p.extradata.map { Data(bytes: $0, count: Int(p.extradata_size)) } ?? Data()
            let lengthSize = ex.first == 1 && ex.count > 21 ? Int(ex[21] & 3) + 1 : 0
            var level: Int?
            if let sd = av_packet_side_data_get(p.coded_side_data, p.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) {
                let r = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVDOVIDecoderConfigurationRecord.self).pointee
                if r.dv_level > 0 { level = Int(r.dv_level) }
            }
            candidates[Int32(k)] = (lengthSize, level)
            area[Int32(k)] = Int(p.width) * Int(p.height)
        }
        guard candidates.count >= 2 else { return nil }
        func check(_ p: UnsafeMutablePointer<AVPacket>) -> (base: Int32, index: Int32, lengthSize: Int, level: Int?)? {
            let k = p.pointee.stream_index
            guard let c = candidates.removeValue(forKey: k), p.pointee.size > 0, let data = p.pointee.data,
                  let (o, l) = rpuNAL(data, Int(p.pointee.size), lengthSize: c.lengthSize),
                  let rpu = dovi_parse_unspec62_nalu(data + o, l) else { return nil }
            defer { dovi_rpu_free(rpu) }
            guard dovi_rpu_get_error(rpu) == nil, let h = dovi_rpu_get_header(rpu) else { return nil }
            defer { dovi_rpu_free_header(h) }
            guard h.pointee.guessed_profile == 7,
                  let base = area.filter({ $0.key != k }).max(by: { $0.value < $1.value })?.key,
                  area[base]! > area[k]! else { return nil }
            return (base, k, c.lengthSize, c.level)
        }
        for p in preread { if let found = check(p) { return found } }
        while !candidates.isEmpty, preread.count < 2000, let p = av_packet_alloc() {
            if av_read_frame(ctx, p) < 0 { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q); break }
            preread.append(p)
            if let found = check(p) { return found }
        }
        return nil
    }

    /// An enhancement-layer packet: keeps its RPU, converted to 8.1, for the base-layer frame with the same presentation time
    private func takeEnhancementLayer(_ p: UnsafeMutablePointer<AVPacket>) {
        let tb = timeBase
        func rescale(_ v: Int64) -> Int64 { v == AV_NOPTS ? AV_NOPTS : av_rescale_q(v, elTimeBase, tb) }
        let dts = rescale(p.pointee.dts != AV_NOPTS ? p.pointee.dts : p.pointee.pts)
        if dts != AV_NOPTS { elLastDTS = max(elLastDTS, dts) }
        let pts = rescale(p.pointee.pts)
        guard pts != AV_NOPTS, p.pointee.size > 0, let data = p.pointee.data,
              let (o, l) = Self.rpuNAL(data, Int(p.pointee.size), lengthSize: elLengthSize),
              let rpu = convertRPU(data + o, l) else { return }
        elRPUs.append((pts, rpu))
        // RPUs whose base-layer frame never comes (dropped before a keyframe after a seek) must not pile up
        if elRPUs.count > 120 { elRPUs.removeFirst(elRPUs.count - 120) }
    }

    /// Sends the held base-layer frames, in order, that have their RPU, or whose RPU can no longer come: the enhancement
    /// layer has passed their presentation time (a frame is decoded before it is shown), too many are waiting, or `flush`
    private func releaseBaseLayer(flush: Bool = false) {
        while let p = heldBL.first {
            let pts = p.pointee.pts != AV_NOPTS ? p.pointee.pts : p.pointee.dts
            var rpu: [UInt8]?
            if pts != AV_NOPTS, let k = elRPUs.firstIndex(where: { $0.pts == pts }) {
                rpu = elRPUs.remove(at: k).nal
            } else {
                let passed = pts != AV_NOPTS && elLastDTS != Int64.min && elLastDTS > pts
                guard flush || passed || heldBL.count > 48 else { break }
                // Its RPU came before the point reading started. A keyframe opens a shot, so the next frame's metadata
                // is the closest match; a frame without any would make the system leave Dolby Vision for a moment.
                if pts != AV_NOPTS, let next = elRPUs.filter({ $0.pts > pts }).min(by: { $0.pts < $1.pts }) {
                    rpu = next.nal
                    rpuBorrowed += 1
                } else {
                    rpuMissing += 1
                }
            }
            heldBL.removeFirst()
            if let sb = makeVideoSample(p, rpu: rpu) { pendingVideo.append(sb) }
            var q: UnsafeMutablePointer<AVPacket>? = p
            av_packet_free(&q)
        }
    }

    private func clearEnhancementLayer() {
        for p in heldBL { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        heldBL.removeAll()
        elRPUs.removeAll()
        elLastDTS = Int64.min
    }

    /// A video packet as a sample for the system decoder. rpu: an 8.1 RPU NAL (header included) to append to the access unit
    private func makeVideoSample(_ pkt: UnsafeMutablePointer<AVPacket>, rpu: [UInt8]? = nil) -> CMSampleBuffer? {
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
        if let rpu {
            var c = converted ?? Array(UnsafeBufferPointer(start: pkt.pointee.data, count: Int(pkt.pointee.size)))
            for k in stride(from: nalLenSize - 1, through: 0, by: -1) { c.append(UInt8((rpu.count >> (8 * k)) & 0xff)) }
            c.append(contentsOf: rpu)
            converted = c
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
