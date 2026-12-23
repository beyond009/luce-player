// Remembers subtitle choices per TV series (shared across episodes) or per movie/file, and subtitle delays per file.
// Visual style (size, colour, look, position) is already persisted globally by SubtitleStyle in UserDefaults.

import Foundation

enum SubtitleTrackSpec: Codable, Equatable {
    case off
    case embedded(language: String, title: String, codec: String, ordinal: Int, isBitmap: Bool)
    case external(tags: [String], name: String, ext: String, ordinal: Int, filePath: String?)

    struct EmbeddedCandidate: Equatable {
        let index: Int32
        let language: String
        let title: String
        let codec: String
        let isBitmap: Bool
    }

    struct ExternalCandidate: Equatable {
        let index: Int
        let url: URL
        let name: String
        let hasText: Bool
    }

    enum MatchResult: Equatable {
        case off
        case embedded(Int32)
        case external(Int)
    }

    private static func norm(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Detects Simplified vs Traditional Chinese hints in a track title so matching prefers the same script.
    private static func chineseScript(in title: String) -> String? {
        let t = title.lowercased()
        let simp = ["简", "chs", "hans", "simplified", "zh-cn", "gb"].contains { t.contains($0) }
        let trad = ["繁", "cht", "hant", "traditional", "zh-tw", "zh-hk", "big5"].contains { t.contains($0) }
        if simp && !trad { return "hans" }
        if trad && !simp { return "hant" }
        return nil
    }

    private static func tagLanguageIDs(_ tags: [String]) -> Set<String> {
        var ids = Set<String>()
        for tag in tags {
            for lang in TrackLanguage.all where lang.score(language: tag, title: tag) > 0 {
                ids.insert(lang.id)
            }
        }
        return ids
    }

    func match(embedded: [EmbeddedCandidate],
               externals: [ExternalCandidate],
               isSecond: Bool,
               sameFile: Bool,
               excludeEmbedded: Int32? = nil,
               excludeExternal: Int? = nil) -> MatchResult? {
        switch self {
        case .off:
            return .off

        case .embedded(let lang, let title, let codec, let ordinal, _):
            let wantLang = Self.norm(lang)
            let wantTitle = Self.norm(title)
            let wantCodec = Self.norm(codec)
            let wantScript = Self.chineseScript(in: wantTitle)

            var best: (index: Int32, score: Int, dist: Int)?
            for (pos, c) in embedded.enumerated() {
                if isSecond && c.isBitmap { continue }
                if let ex = excludeEmbedded, c.index == ex { continue }
                let cLang = Self.norm(c.language)
                let cTitle = Self.norm(c.title)
                let cCodec = Self.norm(c.codec)

                var score = 0
                if !wantLang.isEmpty && cLang == wantLang && !wantTitle.isEmpty && cTitle == wantTitle && cCodec == wantCodec {
                    score = 100
                } else if !wantLang.isEmpty && cLang == wantLang && cTitle == wantTitle && !wantTitle.isEmpty {
                    score = 90
                } else if !wantLang.isEmpty && cLang == wantLang {
                    if let ws = wantScript, let cs = Self.chineseScript(in: cTitle) {
                        score = (ws == cs) ? 75 : 30
                    } else if wantScript != nil {
                        score = 45
                    } else {
                        score = 60
                    }
                } else if wantLang.isEmpty && !wantTitle.isEmpty && cTitle == wantTitle {
                    score = 70
                } else if wantLang.isEmpty && wantTitle.isEmpty && cLang.isEmpty && cTitle.isEmpty && pos == ordinal {
                    score = 40
                }
                guard score > 0 else { continue }
                let dist = abs(pos - ordinal)
                if let b = best {
                    if score > b.score || (score == b.score && dist < b.dist) { best = (c.index, score, dist) }
                } else {
                    best = (c.index, score, dist)
                }
            }
            return best.map { .embedded($0.index) }

        case .external(let tags, let name, _, let ordinal, let filePath):
            let eligible = externals.filter { (!isSecond || $0.hasText) && $0.index != excludeExternal }
            if sameFile, let fp = filePath, let hit = eligible.first(where: { $0.url.path == fp }) {
                return .external(hit.index)
            }
            if !name.isEmpty, let hit = eligible.first(where: { $0.name == name }) {
                return .external(hit.index)
            }
            if !tags.isEmpty {
                if let hit = eligible.first(where: { TrackLanguage.fileTags($0.url) == tags }) {
                    return .external(hit.index)
                }
                let wantIDs = Self.tagLanguageIDs(tags)
                if !wantIDs.isEmpty {
                    var best: (index: Int, score: Int)?
                    for c in eligible {
                        let cTags = TrackLanguage.fileTags(c.url)
                        var score = 0
                        for id in wantIDs {
                            if let lang = TrackLanguage.find(id) {
                                score = max(score, cTags.map { lang.score(language: $0, title: $0) }.max() ?? 0)
                            }
                        }
                        if score > 0 && (best == nil || score > best!.score) { best = (c.index, score) }
                    }
                    if let best { return .external(best.index) }
                }
                return nil
            }
            if let hit = eligible.first(where: { $0.index == ordinal && TrackLanguage.fileTags($0.url).isEmpty }) {
                return .external(hit.index)
            }
            return nil
        }
    }
}

enum SubtitleStore {
    struct TrackPref: Codable, Equatable {
        var primary: SubtitleTrackSpec?
        var second: SubtitleTrackSpec?
        var updatedAt: Double
    }

    struct DelayPref: Codable, Equatable {
        var delay1: Double
        var delay2: Double
        var updatedAt: Double
    }

    static let tracksKey = "savedSubtitleTracks"
    static let delaysKey = "savedSubtitleDelays"
    private static let maxEntries = 300

    static func trackScopeKey(for url: URL, libraryScope: String?) -> String {
        if let libraryScope { return libraryScope }
        if url.isFileURL {
            let parsed = NameParser.parse(path: url.path)
            if parsed.kind == .episode && !parsed.title.isEmpty {
                let dir = url.deletingLastPathComponent().resolvingSymlinksInPath().path
                return "folderShow:\(dir)|\(parsed.title.lowercased())"
            }
            return "file:\(url.resolvingSymlinksInPath().path)"
        }
        return "url:\(NetSource.withoutPassword(url.absoluteString))"
    }

    static func fileKey(for url: URL, remotePath: String? = nil) -> String {
        if let remotePath { return "remote:\(remotePath)" }
        if url.isFileURL { return "file:\(url.resolvingSymlinksInPath().path)" }
        return "url:\(NetSource.withoutPassword(url.absoluteString))"
    }

    private static func loadDict<T: Codable>(_ key: String, defaults: UserDefaults) -> [String: T] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: T].self, from: data)) ?? [:]
    }

    private static func saveDict<T: Codable>(_ dict: [String: T], key: String, defaults: UserDefaults, updatedAt: (T) -> Double) {
        var out = dict
        if out.count > maxEntries {
            let drop = out.sorted { updatedAt($0.value) < updatedAt($1.value) }.prefix(out.count - maxEntries)
            for (k, _) in drop { out.removeValue(forKey: k) }
        }
        if let data = try? JSONEncoder().encode(out) {
            defaults.set(data, forKey: key)
        }
    }

    static func loadTrackPref(scope: String, defaults: UserDefaults = .standard) -> TrackPref? {
        loadDict(tracksKey, defaults: defaults)[scope]
    }

    static func saveTrackPref(scope: String,
                              primary: SubtitleTrackSpec? = nil,
                              second: SubtitleTrackSpec? = nil,
                              enabled: Bool = true,
                              defaults: UserDefaults = .standard) {
        guard enabled else { return }
        var dict: [String: TrackPref] = loadDict(tracksKey, defaults: defaults)
        var pref = dict[scope] ?? TrackPref(primary: nil, second: nil, updatedAt: 0)
        if let primary { pref.primary = primary }
        if let second { pref.second = second }
        pref.updatedAt = Date().timeIntervalSince1970
        dict[scope] = pref
        saveDict(dict, key: tracksKey, defaults: defaults, updatedAt: \.updatedAt)
    }

    static func loadDelayPref(fileKey: String, defaults: UserDefaults = .standard) -> DelayPref? {
        loadDict(delaysKey, defaults: defaults)[fileKey]
    }

    static func saveDelayPref(fileKey: String,
                              delay1: Double,
                              delay2: Double,
                              enabled: Bool = true,
                              defaults: UserDefaults = .standard) {
        guard enabled else { return }
        var dict: [String: DelayPref] = loadDict(delaysKey, defaults: defaults)
        if abs(delay1) < 0.001 && abs(delay2) < 0.001 {
            dict.removeValue(forKey: fileKey)
        } else {
            dict[fileKey] = DelayPref(delay1: delay1, delay2: delay2, updatedAt: Date().timeIntervalSince1970)
        }
        saveDict(dict, key: delaysKey, defaults: defaults, updatedAt: \.updatedAt)
    }
}
