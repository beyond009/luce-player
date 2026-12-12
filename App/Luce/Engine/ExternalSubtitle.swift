// 外挂字幕: 视频旁边的同名字幕文件 (SRT/ASS/SSA/VTT/SUP), 或拖进窗口的字幕文件。
// 整个文件一次读完 (字幕文件很小), 事件全部放在内存里, 跳转时不需要再读。
// 文本字幕如果不是 UTF-8 (中文 SRT 常见 GBK), 先按 GB18030 转成 UTF-8 再交给 FFmpeg。

import Foundation

struct ExternalSubtitle {
    let url: URL
    var name: String
    let events: [SubEvent]
    /// ASS/SSA 文件内容 (UTF-8), 交给 libass
    var assData: Data?

    static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sup", "sub"]

    /// 找出视频旁边的字幕: 文件名以视频名开头, 例如 movie.srt / movie.zh.ass / movie.chs.srt
    static func candidates(for video: URL) -> [URL] {
        let dir = video.deletingLastPathComponent()
        let base = video.deletingPathExtension().lastPathComponent.lowercased()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter {
            extensions.contains($0.pathExtension.lowercased())
                && $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(base)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 显示名: 去掉视频名前缀, 例如 "movie.chs.srt" -> "chs.srt (外挂)"
    static func displayName(_ url: URL, video: URL?) -> String {
        var n = url.lastPathComponent
        if let v = video {
            let base = v.deletingPathExtension().lastPathComponent
            if n.lowercased().hasPrefix(base.lowercased()) && n.count > base.count {
                n = String(n.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: ".-_ "))
            }
        }
        return n + String(localized: " (外挂)")
    }

    static func load(_ url: URL, video: URL?, videoSize: CGSize) -> ExternalSubtitle? {
        var path = url.path
        var temp: URL?
        defer { if let temp { try? FileManager.default.removeItem(at: temp) } }

        // 编码: 文本字幕不是 UTF-8 (或 UTF-16 BOM) 时按 GB18030 转换
        let isText = ["srt", "ass", "ssa", "vtt"].contains(url.pathExtension.lowercased())
        if isText, let data = try? Data(contentsOf: url),
           !(data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])),
           String(data: data, encoding: .utf8) == nil {
            let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) {
                let t = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
                try? s.data(using: .utf8)?.write(to: t)
                temp = t
                path = t.path
            }
        }

        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, path, nil, nil) == 0, let ctx else { return nil }
        defer { var c: UnsafeMutablePointer<AVFormatContext>? = ctx; avformat_close_input(&c) }
        guard avformat_find_stream_info(ctx, nil) >= 0 else { return nil }
        let idx = av_find_best_stream(ctx, AVMEDIA_TYPE_SUBTITLE, -1, -1, nil, 0)
        guard idx >= 0, let st = ctx.pointee.streams[Int(idx)],
              let dec = SubtitleDecoder(stream: st, index: idx, videoSize: videoSize) else { return nil }

        let pkt = av_packet_alloc()
        defer { var p = pkt; av_packet_free(&p) }
        var events: [SubEvent] = []
        while av_read_frame(ctx, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            guard pkt!.pointee.stream_index == idx, let ev = dec.decode(pkt!) else { continue }
            // "直到下一条" 的事件在下一条开始时结束
            if let last = events.indices.last, events[last].end == .infinity { events[last].end = ev.start }
            events.append(ev)
        }
        events.sort { $0.start < $1.start }
        var sub = ExternalSubtitle(url: url, name: displayName(url, video: video), events: events)
        if ["ass", "ssa"].contains(url.pathExtension.lowercased()) { sub.assData = FileManager.default.contents(atPath: path) }
        return sub
    }
}
