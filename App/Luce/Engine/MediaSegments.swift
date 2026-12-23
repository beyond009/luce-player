// Intro / recap / credits / preview segments: pure parsers for Jellyfin / Emby markers, embedded chapters,
// and TheIntroDB, plus a small cached online client and the SegmentSkipper state machine.

import Foundation

struct MediaSegment: Equatable, Hashable {
    enum Kind: String, Equatable, Hashable, CaseIterable {
        case recap, intro, outro, preview
    }
    enum Source: String, Equatable, Hashable {
        case server, chapters, online
    }

    let kind: Kind
    let start: Double
    let end: Double
    let source: Source
}

enum MediaSegments {
    // MARK: Embedded chapters

    private static let recapTitles: Set<String> = [
        "recap", "previously", "previously on", "last time",
        "前情", "前情提要", "前情回顾", "前情回顧", "前回", "前回あらすじ", "あらすじ",
    ]
    private static let introTitles: Set<String> = [
        "intro", "introduction", "opening", "opening credits", "opening theme", "opening song",
        "opening sequence", "main title", "main titles", "title sequence", "theme", "theme song",
        "片头", "片头曲", "片頭", "片頭曲", "开场", "開場", "主题曲", "主題曲", "オープニング", "opテーマ",
    ]
    private static let outroTitles: Set<String> = [
        "outro", "ending", "ending credits", "ending theme", "ending song", "end credits",
        "closing", "closing credits", "closing theme", "credits", "end titles", "staff", "staff roll",
        "片尾", "片尾曲", "演职员表", "演職員表", "制作人员", "製作人員", "エンディング", "edテーマ", "クレジット",
    ]
    private static let previewTitles: Set<String> = [
        "preview", "next episode", "next episode preview", "next time", "teaser",
        "下集预告", "下集預告", "预告", "預告", "次回予告", "予告",
    ]

    private static func normalizeTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if let r = s.range(of: #"^\d+[\.\-:\s]+"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func classifyChapter(_ raw: String) -> MediaSegment.Kind? {
        let t = normalizeTitle(raw)
        guard !t.isEmpty else { return nil }
        if recapTitles.contains(t) { return .recap }
        if introTitles.contains(t)
            || t.range(of: #"^op\s*\d*[a-z]?$"#, options: .regularExpression) != nil
            || t.range(of: #"^(opening|intro)(\s+(credits|theme|song|sequence|title|titles))?$"#, options: .regularExpression) != nil {
            return .intro
        }
        if outroTitles.contains(t)
            || t.range(of: #"^ed\s*\d*[a-z]?$"#, options: .regularExpression) != nil
            || t.range(of: #"^(ending|outro|closing)(\s+(credits|theme|song|sequence|title|titles))?$"#, options: .regularExpression) != nil {
            return .outro
        }
        if previewTitles.contains(t) { return .preview }
        return nil
    }

    static func fromChapters(_ chapters: [Chapter], duration: Double) -> [MediaSegment] {
        guard !chapters.isEmpty else { return [] }
        let sorted = chapters.sorted { $0.start < $1.start }
        var out: [MediaSegment] = []
        for (i, c) in sorted.enumerated() {
            guard let kind = classifyChapter(c.title) else { continue }
            let start = max(0, c.start)
            var end: Double
            if c.end > c.start + 0.5 {
                end = c.end
            } else if i + 1 < sorted.count, sorted[i + 1].start > c.start {
                end = sorted[i + 1].start
            } else {
                end = duration
            }
            if duration > 0 { end = min(end, duration) }
            let len = end - start
            guard len >= 5 else { continue }
            if duration > 0 {
                switch kind {
                case .intro, .recap:
                    let maxLen = duration < 120 ? duration * 0.5 : min(360, duration * 0.35)
                    guard start < duration * 0.5, len <= maxLen else { continue }
                case .outro, .preview:
                    let maxLen = duration < 120 ? duration * 0.5 : min(900, duration * 0.4)
                    guard start >= duration * 0.5, len <= maxLen else { continue }
                }
            }
            out.append(MediaSegment(kind: kind, start: start, end: end, source: .chapters))
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: Jellyfin 10.10+ MediaSegments

    private static func jellyfinKind(_ raw: Any?) -> MediaSegment.Kind? {
        if let s = (raw as? String)?.lowercased() {
            switch s {
            case "intro": return .intro
            case "outro": return .outro
            case "recap": return .recap
            case "preview": return .preview
            default: return nil
            }
        }
        if let n = raw as? Int {
            switch n {
            case 5: return .intro
            case 4: return .outro
            case 3: return .recap
            case 2: return .preview
            default: return nil
            }
        }
        return nil
    }

    static func fromJellyfin(_ json: [String: Any], duration: Double) -> [MediaSegment] {
        guard let items = json["Items"] as? [[String: Any]] else { return [] }
        var out: [MediaSegment] = []
        for it in items {
            guard let kind = jellyfinKind(it["Type"]),
                  let st = (it["StartTicks"] as? NSNumber)?.doubleValue,
                  let et = (it["EndTicks"] as? NSNumber)?.doubleValue else { continue }
            let start = max(0, st / 1e7)
            var end = et / 1e7
            if duration > 0 { end = min(end, duration) }
            guard end - start >= 3 else { continue }
            out.append(MediaSegment(kind: kind, start: start, end: end, source: .server))
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: Emby chapters & markers

    static func fromEmbyChapters(_ chapters: [[String: Any]], duration: Double) -> [MediaSegment] {
        guard !chapters.isEmpty else { return [] }
        let entries: [(name: String, start: Double, marker: String)] = chapters.compactMap { c in
            guard let ticks = (c["StartPositionTicks"] as? NSNumber)?.doubleValue else { return nil }
            return (
                name: c["Name"] as? String ?? "",
                start: max(0, ticks / 1e7),
                marker: (c["MarkerType"] as? String ?? "").lowercased()
            )
        }.sorted { $0.start < $1.start }

        var marked: [MediaSegment] = []
        for (i, e) in entries.enumerated() {
            switch e.marker {
            case "introstart":
                let endEntry = entries[(i + 1)...].first { $0.marker == "introend" }
                var end = endEntry?.start ?? (i + 1 < entries.count ? entries[i + 1].start : duration)
                if duration > 0 { end = min(end, duration) }
                if end - e.start >= 3 {
                    marked.append(MediaSegment(kind: .intro, start: e.start, end: end, source: .server))
                }
            case "creditsstart":
                let nextOther = entries[(i + 1)...].first { $0.marker != "creditsstart" && $0.start > e.start }
                var end = nextOther?.start ?? duration
                if duration > 0 { end = min(end, duration) }
                if end - e.start >= 3 {
                    marked.append(MediaSegment(kind: .outro, start: e.start, end: end, source: .server))
                }
            default:
                break
            }
        }
        if !marked.isEmpty { return marked.sorted { $0.start < $1.start } }

        let plain = entries.map { Chapter(title: $0.name, start: $0.start) }
        return fromChapters(plain, duration: duration)
    }

    // MARK: TheIntroDB

    static func fromTheIntroDB(_ json: [String: Any], duration: Double) -> [MediaSegment] {
        let map: [(String, MediaSegment.Kind)] = [
            ("recap", .recap),
            ("intro", .intro),
            ("credits", .outro),
            ("preview", .preview),
        ]
        var out: [MediaSegment] = []
        for (key, kind) in map {
            guard let list = json[key] as? [[String: Any]] else { continue }
            for entry in list {
                let startMS = (entry["start_ms"] as? NSNumber)?.doubleValue ?? 0
                let endMS = (entry["end_ms"] as? NSNumber)?.doubleValue
                let start = max(0, startMS / 1000.0)
                var end: Double
                if let endMS {
                    end = endMS / 1000.0
                } else if duration > 0 {
                    end = duration
                } else {
                    continue
                }
                guard end > start + 3 else { continue }
                if duration > 0 {
                    guard start < duration - 1 else { continue }
                    if kind == .intro || kind == .recap {
                        guard start <= duration * 0.6, end <= duration + 30 else { continue }
                    }
                    end = min(end, duration)
                }
                guard end > start + 3 else { continue }
                out.append(MediaSegment(kind: kind, start: start, end: end, source: .online))
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: Merge (per-kind priority: server > chapters > online)

    static func merge(server: [MediaSegment], chapters: [MediaSegment], online: [MediaSegment]) -> [MediaSegment] {
        var out: [MediaSegment] = []
        for kind in MediaSegment.Kind.allCases {
            let s = server.filter { $0.kind == kind }
            if !s.isEmpty { out += s; continue }
            let c = chapters.filter { $0.kind == kind }
            if !c.isEmpty { out += c; continue }
            out += online.filter { $0.kind == kind }
        }
        return out.sorted { $0.start < $1.start }
    }
}

// MARK: Online lookup (TheIntroDB)

enum IntroDB {
    static let defaultBaseURL = "https://api.theintrodb.org/v4/media"
    static var baseURL: String {
        if let s = UserDefaults.standard.string(forKey: "introDBBaseURL"), !s.isEmpty { return s }
        return defaultBaseURL
    }

    private static let hitTTL: TimeInterval = 14 * 24 * 3600
    private static let missTTL: TimeInterval = 24 * 3600

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    private static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Luce/introdb", isDirectory: true)
    }

    private static func diskURL(tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool) -> URL {
        cacheDirectory.appendingPathComponent("\(isMovie ? "m" : "t")_\(tmdbID)_\(season ?? 0)_\(episode ?? 0).json")
    }

    private static func readDisk(_ file: URL) -> Data?? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let mtime = attrs[.modificationDate] as? Date,
              let data = try? Data(contentsOf: file) else { return nil }
        let age = Date().timeIntervalSince(mtime)
        if data.isEmpty {
            return age < missTTL ? .some(nil) : nil
        }
        return age < hitTTL ? .some(data) : nil
    }

    private static func writeDisk(_ file: URL, data: Data?) {
        let dir = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (data ?? Data()).write(to: file, options: .atomic)
    }

    private actor Cache {
        private var store: [String: Data?] = [:]
        private var inflight: [String: Task<Data?, Never>] = [:]

        func resolve(key: String, diskFile: URL?, url: URL) async -> Data? {
            if let hit = store[key] { return hit }
            if let diskFile, let diskHit = IntroDB.readDisk(diskFile) {
                store[key] = diskHit
                return diskHit
            }
            if let existing = inflight[key] { return await existing.value }
            let task = Task<Data?, Never> {
                do {
                    let (d, resp) = try await IntroDB.session.data(from: url)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code == 200 {
                        if let diskFile { IntroDB.writeDisk(diskFile, data: d) }
                        return d
                    }
                    if code == 404 {
                        if let diskFile { IntroDB.writeDisk(diskFile, data: nil) }
                        return Data()
                    }
                } catch {}
                return nil
            }
            inflight[key] = task
            let result = await task.value
            inflight[key] = nil
            if let result {
                if store.count > 256 { store.removeAll() }
                store[key] = result.isEmpty ? nil : result
                return result.isEmpty ? nil : result
            }
            return nil
        }
    }
    private static let cache = Cache()

    static func prefetch(tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool) {
        Task.detached(priority: .utility) {
            _ = await fetch(tmdbID: tmdbID, season: season, episode: episode, isMovie: isMovie, duration: 0)
        }
    }

    static func fetch(tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool, duration: Double) async -> [MediaSegment] {
        let base = baseURL
        guard var comps = URLComponents(string: base) else { return [] }
        var items = [URLQueryItem(name: "tmdb_id", value: String(tmdbID))]
        if !isMovie {
            guard let season, let episode else { return [] }
            items.append(URLQueryItem(name: "season", value: String(season)))
            items.append(URLQueryItem(name: "episode", value: String(episode)))
        }
        comps.queryItems = items
        guard let url = comps.url else { return [] }

        let key = "\(base)|\(isMovie ? "m" : "t"):\(tmdbID):\(season ?? 0):\(episode ?? 0)"
        let diskFile = base == defaultBaseURL ? diskURL(tmdbID: tmdbID, season: season, episode: episode, isMovie: isMovie) : nil
        guard let data = await cache.resolve(key: key, diskFile: diskFile, url: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return MediaSegments.fromTheIntroDB(json, duration: duration)
    }
}

// MARK: Playback state machine

struct SegmentSkipper {
    enum SkipAction: Equatable {
        case seek(to: Double, segment: MediaSegment)
        case playNext(segment: MediaSegment)

        var segment: MediaSegment {
            switch self {
            case .seek(_, let s), .playNext(let s): return s
            }
        }
    }

    struct Evaluation: Equatable {
        var prompt: SkipAction? = nil
        var autoAction: SkipAction? = nil
    }

    private(set) var segments: [MediaSegment] = []
    private var autoSkipped: Set<MediaSegment> = []

    mutating func reset() {
        segments = []
        autoSkipped = []
    }

    mutating func setSegments(_ s: [MediaSegment]) {
        segments = s.sorted { $0.start < $1.start }
    }

    mutating func markSkipped(_ seg: MediaSegment) {
        autoSkipped.insert(seg)
    }

    mutating func evaluate(time t: Double, duration: Double, playing: Bool, hasNext: Bool, loopActive: Bool,
                           mode: Prefs.SkipSegmentsMode) -> Evaluation {
        guard mode != .off, duration > 0 else { return Evaluation() }
        guard let seg = segments.first(where: { $0.start <= t && t < $0.end - 0.5 }) else { return Evaluation() }
        let action: SkipAction?
        switch seg.kind {
        case .intro, .recap:
            action = seg.end < duration - 1 ? .seek(to: seg.end, segment: seg) : nil
        case .outro, .preview:
            if seg.end >= duration - 5 {
                action = hasNext ? .playNext(segment: seg) : nil
            } else {
                action = .seek(to: seg.end, segment: seg)
            }
        }
        guard let action else { return Evaluation() }
        if mode == .auto && playing && !loopActive && !autoSkipped.contains(seg) {
            autoSkipped.insert(seg)
            return Evaluation(prompt: nil, autoAction: action)
        }
        return Evaluation(prompt: action, autoAction: nil)
    }
}
