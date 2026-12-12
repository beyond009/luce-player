// 用户设置 (设置窗口里改的选项)。都存在 UserDefaults, 读的地方直接用 Prefs.xxx。

import Foundation

enum Prefs {
    private static var d: UserDefaults { .standard }

    static func registerDefaults() {
        d.register(defaults: [
            "resumePlayback": true,
            "autoPlayNext": true,
            "skipSeconds": 10.0,
            "preferredAudioLanguage": "",
            "preferredSubtitleLanguage": "",
            "deinterlace": true,
        ])
        deinterlaceEnabled = deinterlace
    }

    /// Deinterlace interlaced video (DVD, TV recordings): sends it to the software path with bwdif. From the next file opened
    static var deinterlace: Bool { d.bool(forKey: "deinterlace") }

    /// 从上次的位置继续播放
    static var resumePlayback: Bool { d.bool(forKey: "resumePlayback") }
    /// 播完自动播放同文件夹 / 片库里的下一个
    static var autoPlayNext: Bool { d.bool(forKey: "autoPlayNext") }
    /// ← → 和控制栏按钮跳转的秒数
    static var skipSeconds: Double {
        let v = d.double(forKey: "skipSeconds")
        return [5, 10, 15, 30].contains(v) ? v : 10
    }
    /// 首选音轨语言 (TrackLanguage 的 id), "" = 按文件的默认轨
    static var preferredAudioLanguage: String { d.string(forKey: "preferredAudioLanguage") ?? "" }
    /// 首选字幕语言, "" = 按文件的默认轨, "off" = 默认不显示字幕
    static var preferredSubtitleLanguage: String { d.string(forKey: "preferredSubtitleLanguage") ?? "" }
}

/// 设置里可选的语言, 以及怎么认出一条音轨 / 字幕轨是这种语言
struct TrackLanguage {
    let id: String
    let title: String
    let codes: Set<String>          // 轨道 language 标签 (ISO 639-2 / 639-1)
    let titleHints: [String]        // 轨道标题里的关键字 (小写), 用来区分简体 / 繁体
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

    /// 0 = 不是这种语言; 越大越合适 (标题关键字也对上 > 只有语言标签对上)
    func score(language: String, title: String) -> Int {
        let lang = language.lowercased(), t = title.lowercased()
        // 粤语轨常被标成 chi, 只能靠标题认
        if id.hasPrefix("zh") && (t.contains("粤") || t.contains("粵") || t.contains("cantonese")) { return 0 }
        let codeOK = codes.contains(lang)
        let hintOK = titleHints.contains { t.contains($0) }
        if excludeHints.contains(where: { t.contains($0) }) && !hintOK { return 0 }
        if codeOK && hintOK { return 3 }
        if hintOK && (lang.isEmpty || lang == "und") { return 2 }
        if codeOK { return titleHints.isEmpty ? 3 : 1 }
        return 0
    }

    /// 外挂字幕文件名里的语言标记: "ep01.chs.srt" → ["chs"], "Movie.2019.en.forced.srt" → [..., "en", "forced"]
    static func fileTags(_ url: URL) -> [String] {
        Array(url.deletingPathExtension().lastPathComponent.lowercased().split(separator: ".").dropFirst().map(String.init))
    }

    /// 文件名标记出来的语言是不是这种 (0 = 不是或没标)
    func fileScore(_ url: URL) -> Int { Self.fileTags(url).map { score(language: $0, title: $0) }.max() ?? 0 }

    /// 文件名里有没有任何认得出的语言标记
    static func fileIsTagged(_ url: URL) -> Bool { all.contains { $0.fileScore(url) > 0 } }

    /// 打开时自动用哪个外挂字幕 (nil = 不用外挂, 用内封轨):
    /// 设了首选语言时, 先找文件名标记对上的外挂; 外挂都标的是别的语言、而内封轨里有首选语言, 就用内封的;
    /// 其他情况 (没设首选语言、外挂没标语言) 用外挂, 放在旁边通常就是想用它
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
