// Guesses what a file is from its path: a film (title + year) or an episode (show + season + episode).
// Looks only at the file name and the two folders above it, never the disk or network. Rules are in the examples in App/Tests/NameParserTests.swift.

import Foundation

struct ParsedName: Equatable, CustomStringConvertible {
    enum Kind: String { case movie, episode }
    var kind: Kind
    var title: String            // Film title / show title
    var year: Int?
    var season: Int?
    var episode: Int?
    var endEpisode: Int?         // One file with several episodes (S01E01E02)

    init(kind: Kind, title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil, endEpisode: Int? = nil) {
        self.kind = kind; self.title = title; self.year = year
        self.season = season; self.episode = episode; self.endEpisode = endEpisode
    }

    var description: String {
        var s = "\(kind.rawValue) “\(title)”"
        if let year { s += " (\(year))" }
        if let season, let episode { s += String(format: " S%02dE%02d", season, episode) }
        if let endEpisode { s += "-E\(endEpisode)" }
        return s
    }
}

enum NameParser {
    // MARK: Public interface

    /// folder: the path is a folder standing for one title (a Blu-ray disc folder), so its name has no extension to drop
    static func parse(path: String, folder: Bool = false) -> ParsedName {
        let comps = path.split(separator: "/").map(String.init)
        let file = comps.last ?? path
        let base = folder ? file : (file as NSString).deletingPathExtension
        let parent = comps.count >= 2 ? comps[comps.count - 2] : ""
        let grand = comps.count >= 3 ? comps[comps.count - 3] : ""

        if let ep = parseEpisode(base: base, parent: parent, grand: grand) { return ep }
        // Disc folders are often named after the disc label (AVATAR_DISC1); the folder above with a year names the film
        if folder, movieFrom(base).year == nil, movieFrom(parent).year != nil { return movieFrom(parent) }
        return parseMovie(base: base, parent: parent)
    }

    /// Samples, extras, trailers etc., kept out of the library
    static func isExtra(path: String) -> Bool {
        let comps = path.lowercased().split(separator: "/").map(String.init)
        let folders = Set(comps.dropLast())
        if !folders.isDisjoint(with: extraFolders) { return true }
        let base = ((comps.last ?? "") as NSString).deletingPathExtension
        if base == "sample" || base.hasPrefix("sample-") || base.hasPrefix("sample.") { return true }
        return ["-sample", ".sample", "_sample", "-trailer", ".trailer"].contains { base.hasSuffix($0) }
    }

    // MARK: Episodes

    private static func parseEpisode(base: String, parent: String, grand: String) -> ParsedName? {
        let text = stripReleaseGroup(base)

        // Fansub naming made entirely of brackets: [group][show][05][1080p]
        if let r = parseAllBrackets(base) { return r }

        var season: Int?
        var episode: Int?
        var endEpisode: Int?
        var markerStart: String.Index?

        func mark(_ r: Range<String.Index>) {
            if markerStart == nil || r.lowerBound < markerStart! { markerStart = r.lowerBound }
        }

        if let m = firstMatch(#"(?i)(?<![a-z0-9])s(\d{1,2})[ ._-]?e(\d{1,3})(?:[ ._-]?e(\d{1,3}))?(?![0-9])"#, in: text) {
            season = Int(m.group(1, in: text)!); episode = Int(m.group(2, in: text)!)
            endEpisode = m.group(3, in: text).flatMap { Int($0) }
            mark(m.whole(in: text))
        } else if let m = firstMatch(#"(?i)(?<![a-z0-9])(\d{1,2})x(\d{2,3})(?![0-9])"#, in: text) {
            season = Int(m.group(1, in: text)!); episode = Int(m.group(2, in: text)!)
            mark(m.whole(in: text))
        }
        if let m = firstMatch(#"第\s*([0-9一二三四五六七八九十百零两]+)\s*季"#, in: text) {
            if season == nil { season = chineseNumber(m.group(1, in: text)!) }
            mark(m.whole(in: text))
        }
        if episode == nil, let m = firstMatch(#"第\s*([0-9一二三四五六七八九十百零两]+)\s*[集话話]"#, in: text) {
            episode = chineseNumber(m.group(1, in: text)!)
            mark(m.whole(in: text))
        }
        if episode == nil, let m = firstMatch(#"(?i)(?:^|(?<=[ ._\-\[]))(?:episode|ep|e)[ ._]?(\d{1,3})(?=$|[ ._\-\]])"#, in: text) {
            episode = Int(m.group(1, in: text)!)
            mark(m.whole(in: text))
        }
        if episode == nil, let m = firstMatch(#"\s-\s(\d{1,3})(?:v\d)?(?=\s|$|[\[(])"#, in: text) {   // Anime: Show - 03
            episode = Int(m.group(1, in: text)!)
            mark(m.whole(in: text))
        }
        if episode == nil, text.range(of: #"^\d{1,3}$"#, options: .regularExpression) != nil {   // File name is only the episode number: 05.mkv
            episode = Int(text)
            markerStart = text.startIndex
        }
        guard let episode else { return nil }

        // Show name: the text before the marker; failing that, the folder
        var title = markerStart.map { cleanTitle(String(text[..<$0])) } ?? ""
        var year: Int?
        (title, year) = splitTrailingYear(title)

        let parentSeason = seasonFolder(parent)
        if season == nil { season = parentSeason }
        let showFolder = parentSeason != nil ? grand : parent
        let (folderTitle, folderYear) = splitTrailingYear(cleanTitle(stripSeasonWords(stripReleaseGroup(showFolder))))
        if title.isEmpty {
            title = folderTitle
            year = year ?? folderYear
        } else if year == nil, folderYear != nil, folderTitle.caseInsensitiveCompare(title) == .orderedSame {
            year = folderYear   // Dark.S01E01 in the folder "Dark (2017)"
        }
        guard !title.isEmpty else { return nil }
        return ParsedName(kind: .episode, title: title, year: year, season: season ?? 1, episode: episode, endEpisode: endEpisode)
    }

    /// [group][show][05][1080p][CHS]
    private static func parseAllBrackets(_ base: String) -> ParsedName? {
        let t = base.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), t.hasSuffix("]") else { return nil }
        let groups = t.dropFirst().dropLast().components(separatedBy: "][")
        guard groups.count >= 3, !groups.contains(where: { $0.contains("[") || $0.contains("]") }) else { return nil }
        guard let epIdx = groups.indices.dropFirst().first(where: { groups[$0].range(of: #"^\d{1,3}(v\d)?$"#, options: .regularExpression) != nil }),
              let titleIdx = groups.indices.dropFirst().first(where: { $0 < epIdx && !isTag(groups[$0]) })
        else { return nil }
        let ep = Int(groups[epIdx].prefix { $0.isNumber })!
        return ParsedName(kind: .episode, title: groups[titleIdx].trimmingCharacters(in: .whitespaces), season: 1, episode: ep)
    }

    // MARK: Films

    private static func parseMovie(base: String, parent: String) -> ParsedName {
        let fromFile = movieFrom(base)
        let fromFolder = movieFrom(parent)
        // The file name does not look like a title (movie.mkv, empty), or has no year while the folder does: use the folder
        if fromFile.title.isEmpty || genericNames.contains(fromFile.title.lowercased()) { return fromFolder.title.isEmpty ? fromFile : fromFolder }
        if fromFile.year == nil, let fy = fromFolder.year {
            if fromFolder.title.caseInsensitiveCompare(fromFile.title) == .orderedSame { return fromFolder }
            _ = fy
        }
        return fromFile
    }

    private static func movieFrom(_ raw: String) -> ParsedName {
        let text = stripReleaseGroup(raw)
        // Year: the last 19xx/20xx with a title before it (titles may contain numbers, e.g. 2001: A Space Odyssey, 1917, Blade Runner 2049)
        let maxYear = Calendar.current.component(.year, from: Date()) + 1
        var chosen: (range: Range<String.Index>, year: Int)?
        for m in allMatches(#"(?<![0-9])((?:19|20)\d\d)(?![0-9])"#, in: text) {
            let r = m.whole(in: text)
            guard let y = Int(text[r]), y <= maxYear, y >= 1900 else { continue }
            if !cleanTitle(String(text[..<r.lowerBound])).isEmpty { chosen = (r, y) }
        }
        if let c = chosen {
            // What follows the year is more title rather than a technical tag (e.g. 2049 in "Blade.Runner.2049.2017" has already been skipped)
            return ParsedName(kind: .movie, title: cleanTitle(String(text[..<c.range.lowerBound])), year: c.year)
        }
        // No year: cut at the first technical tag
        var end = text.endIndex
        if let m = firstMatch(#"(?i)(?<![a-z0-9])(2160p|1080p|1080i|720p|576p|480p|4k|uhd|bluray|blu-ray|bdrip|remux|web-?dl|webrip|hdtv|x26[45]|h\.?26[45]|hevc|avc|hdr10\+?|hdr|dv|dovi|10bit|atmos|truehd|dts|aac|ac3)(?![a-z0-9])"#, in: text) {
            end = m.whole(in: text).lowerBound
        }
        return ParsedName(kind: .movie, title: cleanTitle(String(text[..<end])), year: nil)
    }

    // MARK: Cleaning up

    private static let extraFolders: Set<String> = ["sample", "samples", "extras", "extra", "featurettes", "featurette",
        "behind the scenes", "deleted scenes", "interviews", "trailers", "trailer", "shorts", "scenes", "other", "bonus",
        "花絮", "特典", "预告片", "预告", "幕后", "sps", "cds", "menus"]
    private static let genericNames: Set<String> = ["movie", "film", "video", "main", "feature", "title", "电影", "正片"]

    /// Removes leading fansub/release-group brackets ([SubsPlease] Show…) but keeps Chinese titles in brackets ([霸王别姬].Farewell…)
    private static func stripReleaseGroup(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), let close = t.firstIndex(of: "]") else { return t }
        let inner = String(t[t.index(after: t.startIndex)..<close])
        let rest = t[t.index(after: close)...].trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
        if rest.isEmpty { return inner }
        if containsCJK(inner) && !containsCJK(rest) { t = inner + " " + rest }   // [Chinese title].English.Name
        else if !rest.hasPrefix("[") || !containsCJK(inner) { t = rest }          // [group] Show
        return t
    }

    /// Technical tags and hashes in square/round brackets removed, separators turned into spaces, leading/trailing punctuation trimmed
    static func cleanTitle(_ s: String) -> String {
        var t = s
        // A bracket that is all tag/hash/empty is deleted; otherwise only the brackets are removed
        t = t.replacingOccurrences(of: #"[\[(]([^\[\]()]*)[\])]"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?i)(?<![a-z0-9])[0-9a-f]{8}(?![a-z0-9])"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[._]"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " -–—:：,，[]()（）【】"))
    }

    private static func isTag(_ s: String) -> Bool {
        s.range(of: #"(?i)^(\d{3,4}p|4k|chs|cht|gb|big5|jp|sc|tc|简体|繁体|简日|繁日|hevc|avc|x26[45]|aac|flac|mp4|mkv|[0-9a-f]{8}|\d{1,3}(v\d)?)$"#,
                options: .regularExpression) != nil
    }

    /// "Season 2", "S01", "第二季", "Specials" -> season number
    static func seasonFolder(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if let m = firstMatch(#"(?i)^(?:season|series|s)[ ._]?(\d{1,2})$"#, in: t) { return Int(m.group(1, in: t)!) }
        if let m = firstMatch(#"^第\s*([0-9一二三四五六七八九十百零两]+)\s*季$"#, in: t) { return chineseNumber(m.group(1, in: t)!) }
        if t.lowercased() == "specials" || t == "特别篇" { return 0 }
        return nil
    }

    private static func stripSeasonWords(_ s: String) -> String {
        s.replacingOccurrences(of: #"第\s*[0-9一二三四五六七八九十百零两]+\s*季"#, with: " ", options: .regularExpression)
         .replacingOccurrences(of: #"(?i)(?<![a-z])(season|series)\s*\d{1,2}"#, with: " ", options: .regularExpression)
    }

    /// "Doctor Who 2005" -> ("Doctor Who", 2005); a year alone is not split off
    private static func splitTrailingYear(_ s: String) -> (String, Int?) {
        guard let m = firstMatch(#"^(.*\S)\s+\(?((?:19|20)\d\d)\)?$"#, in: s) else { return (s, nil) }
        return (m.group(1, in: s)!, Int(m.group(2, in: s)!))
    }

    private static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    /// Arabic numerals or Chinese numerals (一, 十二, 二十三, 一百零五)
    static func chineseNumber(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        var total = 0, current = 0
        for ch in s {
            if let d = digits[ch] { current = d }
            else if ch == "十" { total += (current == 0 ? 1 : current) * 10; current = 0 }
            else if ch == "百" { total += (current == 0 ? 1 : current) * 100; current = 0 }
            else { return nil }
        }
        return total + current
    }

    // MARK: Regex helpers

    private struct Match {
        let result: NSTextCheckingResult
        func whole(in s: String) -> Range<String.Index> { Range(result.range, in: s)! }
        func group(_ k: Int, in s: String) -> String? {
            let r = result.range(at: k)
            guard r.location != NSNotFound, let rr = Range(r, in: s) else { return nil }
            return String(s[rr])
        }
    }

    private static var cache: [String: NSRegularExpression] = [:]
    private static let cacheLock = NSLock()
    private static func regex(_ p: String) -> NSRegularExpression {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let r = cache[p] { return r }
        let r = try! NSRegularExpression(pattern: p)
        cache[p] = r
        return r
    }

    private static func firstMatch(_ p: String, in s: String) -> Match? {
        regex(p).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)).map(Match.init)
    }

    private static func allMatches(_ p: String, in s: String) -> [Match] {
        regex(p).matches(in: s, range: NSRange(s.startIndex..., in: s)).map(Match.init)
    }
}
