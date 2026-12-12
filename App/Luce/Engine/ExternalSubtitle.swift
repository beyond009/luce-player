// External subtitles: subtitle files next to the video with the same name (SRT/ASS/SSA/VTT/SUP), or subtitle files dropped on the window.
// The whole file is read at once (subtitle files are small) and all events are kept in memory, so seeking needs no further reading.
// Text subtitles that are not UTF-8 (Chinese SRT is often GBK) are converted from GB18030 to UTF-8 before FFmpeg gets them.

import Foundation

struct ExternalSubtitle {
    let url: URL
    var name: String
    let events: [SubEvent]
    /// ASS/SSA file contents (UTF-8), for libass
    var assData: Data?

    static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sup", "sub"]

    /// Finds subtitles next to the video: file names starting with the video's name, e.g. movie.srt / movie.zh.ass / movie.chs.srt
    static func candidates(for video: URL) -> [URL] {
        let dir = video.deletingLastPathComponent()
        let base = video.deletingPathExtension().lastPathComponent.lowercased()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter {
            extensions.contains($0.pathExtension.lowercased())
                && $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(base)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Display name: the video-name prefix removed, e.g. "movie.chs.srt" -> "chs.srt (external)"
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

        // Encoding: text subtitles that are not UTF-8 (or UTF-16 with BOM) are converted from GB18030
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
            // "Until the next one" events end when the next one starts
            if let last = events.indices.last, events[last].end == .infinity { events[last].end = ev.start }
            events.append(ev)
        }
        events.sort { $0.start < $1.start }
        var sub = ExternalSubtitle(url: url, name: displayName(url, video: video), events: events)
        if ["ass", "ssa"].contains(url.pathExtension.lowercased()) { sub.assData = FileManager.default.contents(atPath: path) }
        return sub
    }
}
