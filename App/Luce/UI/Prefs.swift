// User settings (options changed in the Settings window). All kept in UserDefaults; read directly as Prefs.xxx.

import Foundation

enum Prefs {
    enum SkipSegmentsMode: String, CaseIterable {
        case button, auto, off
    }

    private static var d: UserDefaults { .standard }

    static func registerDefaults() {
        d.register(defaults: [
            "resumePlayback": true,
            "autoPlayNext": true,
            "skipSegmentsMode": "button",
            "skipSegmentsOnline": true,
            "skipSeconds": 10.0,
            "preferredAudioLanguage": "",
            "preferredSubtitleLanguage": "",
            "deinterlace": true,
            "hardwareDecode": true,
            "hdrOutput": true,
        ])
        deinterlaceEnabled = deinterlace
        hardwareDecodeEnabled = hardwareDecode
    }

    /// Use the system's hardware decoder when it can take the video; off: FFmpeg decodes everything
    static var hardwareDecode: Bool { d.bool(forKey: "hardwareDecode") }
    /// Show HDR video as HDR; off: the system tone-maps it to SDR
    static var hdrOutput: Bool { d.bool(forKey: "hdrOutput") }

    /// Deinterlace interlaced video (DVD, TV recordings): sends it to the software path with bwdif. From the next file opened
    static var deinterlace: Bool { d.bool(forKey: "deinterlace") }

    /// Resume from the last position
    static var resumePlayback: Bool { d.bool(forKey: "resumePlayback") }
    /// When finished, play the next item in the folder / library automatically
    static var autoPlayNext: Bool { d.bool(forKey: "autoPlayNext") }
    /// Intro / credits skipping: show a skip button, skip automatically, or off
    static var skipSegmentsMode: SkipSegmentsMode { SkipSegmentsMode(rawValue: d.string(forKey: "skipSegmentsMode") ?? "") ?? .button }
    /// Query TheIntroDB when server markers and embedded chapters have no intro / credits
    static var skipSegmentsOnline: Bool { d.bool(forKey: "skipSegmentsOnline") }
    /// Seconds skipped by ← → and the control buttons
    static var skipSeconds: Double {
        let v = d.double(forKey: "skipSeconds")
        return [5, 10, 15, 30].contains(v) ? v : 10
    }
    /// Preferred audio language (a TrackLanguage id), "" = the file's default track
    static var preferredAudioLanguage: String { d.string(forKey: "preferredAudioLanguage") ?? "" }
    /// Preferred subtitle language, "" = the file's default track, "off" = no subtitles by default
    static var preferredSubtitleLanguage: String { d.string(forKey: "preferredSubtitleLanguage") ?? "" }
}

/// Languages offered in settings, and how an audio / subtitle track is recognized as one
struct TrackLanguage {
    let id: String
    let title: String
    let codes: Set<String>          // Track language tags (ISO 639-2 / 639-1)
    let titleHints: [String]        // Keywords in track titles (lower case), to tell Simplified from Traditional
    let excludeHints: [String]

    static var all: [TrackLanguage] {
        let zh: Set<String> = ["chi", "zho", "zh", "cmn", "chs", "cht", "zh-cn", "zh-tw", "zh-hans", "zh-hant"]
        return [
            TrackLanguage(id: "zh", title: String(localized: "中文"), codes: zh, titleHints: [], excludeHints: []),
            TrackLanguage(id: "zh-Hans", title: String(localized: "简体中文"), codes: zh,
                          titleHints: ["简", "chs", "hans", "simplified", "zh-cn", "gb"], excludeHints: ["繁", "cht", "big5", "hant", "traditional"]),
            TrackLanguage(id: "zh-Hant", title: String(localized: "繁体中文"), codes: zh,
                          titleHints: ["繁", "cht", "big5", "hant", "traditional", "zh-tw", "zh-hk"], excludeHints: ["简", "chs", "hans", "simplified"]),
            TrackLanguage(id: "yue", title: String(localized: "粤语"), codes: ["yue"], titleHints: ["粤", "粵", "cantonese"], excludeHints: []),
            TrackLanguage(id: "en", title: String(localized: "英语"), codes: ["eng", "en"], titleHints: [], excludeHints: []),
            TrackLanguage(id: "ja", title: String(localized: "日语"), codes: ["jpn", "ja"], titleHints: [], excludeHints: []),
            TrackLanguage(id: "ko", title: String(localized: "韩语"), codes: ["kor", "ko"], titleHints: [], excludeHints: []),
            TrackLanguage(id: "fr", title: String(localized: "法语"), codes: ["fre", "fra", "fr"], titleHints: [], excludeHints: []),
            TrackLanguage(id: "de", title: String(localized: "德语"), codes: ["ger", "deu", "de"], titleHints: [], excludeHints: []),
            TrackLanguage(id: "es", title: String(localized: "西班牙语"), codes: ["spa", "es"], titleHints: [], excludeHints: []),
        ]
    }

    static func find(_ id: String) -> TrackLanguage? { all.first { $0.id == id } }

    /// 0 = not this language; higher fits better (title keyword matches too > only the language tag matches)
    func score(language: String, title: String) -> Int {
        let lang = language.lowercased(), t = title.lowercased()
        // Cantonese tracks are often tagged chi and can only be recognized by title
        if id.hasPrefix("zh") && (t.contains("粤") || t.contains("粵") || t.contains("cantonese")) { return 0 }
        let codeOK = codes.contains(lang)
        let hintOK = titleHints.contains { t.contains($0) }
        if excludeHints.contains(where: { t.contains($0) }) && !hintOK { return 0 }
        if codeOK && hintOK { return 3 }
        if hintOK && (lang.isEmpty || lang == "und") { return 2 }
        if codeOK { return titleHints.isEmpty ? 3 : 1 }
        return 0
    }

    /// Language markers in an external subtitle's file name: "ep01.chs.srt" → ["chs"], "Movie.2019.en.forced.srt" → [..., "en", "forced"]
    static func fileTags(_ url: URL) -> [String] {
        Array(url.deletingPathExtension().lastPathComponent.lowercased().split(separator: ".").dropFirst().map(String.init))
    }

    /// Whether the language marked in the file name is this one (0 = no, or unmarked)
    func fileScore(_ url: URL) -> Int { Self.fileTags(url).map { score(language: $0, title: $0) }.max() ?? 0 }

    /// Whether the file name has any recognizable language marker
    static func fileIsTagged(_ url: URL) -> Bool { all.contains { $0.fileScore(url) > 0 } }

    /// Which external subtitle to use on open (nil = none, use the embedded track):
    /// with a preferred language, first an external file whose marker matches; if all external files are marked as other languages and an embedded track has the preferred language, the embedded one;
    /// otherwise (no preferred language, external files unmarked) the external one, since putting it there usually means wanting it
    static func pickExternal(_ subs: [URL], embedded: [Track]) -> Int? {
        guard !subs.isEmpty, Prefs.preferredSubtitleLanguage != "off" else { return nil }
        guard let lang = find(Prefs.preferredSubtitleLanguage) else { return 0 }
        let scores = subs.map { lang.fileScore($0) }
        if let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0 { return best }
        if let k = subs.firstIndex(where: { !fileIsTagged($0) }) { return k }
        let embeddedMatch = embedded.contains { lang.score(language: $0.language, title: $0.title) > 0 }
        return embeddedMatch ? nil : 0
    }
}
