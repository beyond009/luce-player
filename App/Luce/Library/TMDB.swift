// TMDB (themoviedb.org): 给本地片库的电影和剧集找片名 (语言跟随界面)、背景图、简介、每集标题和截图。
// 请求从这台 Mac 直接发到 TMDB (没有我们自己的后端)。用 api.tmdb.org: 它在国内通常能直连,
// api.themoviedb.org 常常连不上 (2026-12 实测)。图片用 images.tmdb.org: 国内能直连,
// 而 image.tmdb.org 不开代理时 TLS 连接会被打断 (下载时两个地址轮流试)。
// 令牌: 设置里用户填的优先, 否则用 app 内置的 (TMDBKey.swift)。
// 服务器 (Jellyfin / Emby) 上的视频不在这里匹配: 服务器自己会刮削。

import Foundation

enum TMDBError: LocalizedError {
    case noToken, badToken, http(Int), network(String)
    var errorDescription: String? {
        switch self {
        case .noToken: return String(localized: "没有 TMDB 令牌")
        case .badToken: return String(localized: "TMDB 令牌无效")
        case .http(let c): return String(localized: "TMDB 返回错误 \(c)")
        case .network(let m): return String(localized: "连不上 TMDB: \(m)")
        }
    }
}

enum TMDB {
    static let apiHosts = ["https://api.tmdb.org/3", "https://api.themoviedb.org/3"]
    static let imageBase = "https://images.tmdb.org/t/p/"
    static let imageHosts = ["images.tmdb.org", "image.tmdb.org"]
    /// 资料语言跟随界面语言: 中文界面 (简/繁) 用 zh-CN, 其余 en-US。
    /// 每个视频记下取资料时的语言 (items.tmdb_lang), 界面语言变了会按已有的 TMDB 编号重新取 (不重新匹配)
    static var language: String {
        (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("zh") ? "zh-CN" : "en-US"
    }

    /// 设置里用户自己的令牌 (v4 读访问令牌, 或 v3 API key)
    static var userToken: String? {
        get { UserDefaults.standard.string(forKey: "tmdbUserToken").flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: "tmdbUserToken") }
    }
    static var token: String? { userToken ?? (tmdbBuiltInToken.isEmpty ? nil : tmdbBuiltInToken) }
    /// 编译时有没有自带令牌 (开源仓库里没有, 自己编译的版本要用户填)
    static var hasBuiltInToken: Bool { !tmdbBuiltInToken.isEmpty }
    static let apiSettingsURL = URL(string: "https://www.themoviedb.org/settings/api")!

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c)
    }()
    private static var workingHost = 0   // 上次能用的地址

    static func get(_ path: String, _ query: [String: String] = [:]) async throws -> [String: Any] {
        guard let token else { throw TMDBError.noToken }
        var lastError: Error = TMDBError.network("?")
        for k in 0..<apiHosts.count {
            let hi = (workingHost + k) % apiHosts.count
            var c = URLComponents(string: apiHosts[hi] + path)!
            var q = query
            q["language"] = q["language"] ?? language
            let isV3Key = !token.contains(".")   // v3 key 是 32 位十六进制, v4 令牌是 JWT
            if isV3Key { q["api_key"] = token }
            c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            var r = URLRequest(url: c.url!)
            if !isV3Key { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (d, resp) = try await session.data(for: r)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 { throw TMDBError.badToken }
                if code == 429 {   // 太快了: 等一下再试同一个地址
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let (d2, r2) = try await session.data(for: r)
                    guard (r2 as? HTTPURLResponse)?.statusCode == 200 else { throw TMDBError.http(429) }
                    workingHost = hi
                    return (try? JSONSerialization.jsonObject(with: d2)) as? [String: Any] ?? [:]
                }
                if code == 404 { return [:] }
                guard code == 200 else { throw TMDBError.http(code) }
                workingHost = hi
                return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
            } catch let e as TMDBError {
                if case .badToken = e { throw e }
                lastError = e
            } catch {
                lastError = TMDBError.network(error.localizedDescription)   // 连不上: 换下一个地址
            }
        }
        throw lastError
    }

    static func image(_ path: Any?, size: String = "w780") -> String? {
        guard let p = path as? String, !p.isEmpty else { return nil }
        return imageBase + size + p
    }

    private static func year(_ s: Any?) -> Int? { (s as? String).flatMap { Int($0.prefix(4)) } }

    // MARK: 搜索

    struct Match: Identifiable {
        var id: Int
        var title: String
        var originalTitle: String?
        var year: Int?
        var overview: String?
        var backdrop: String?
        var poster: String?
    }

    private static func match(_ r: [String: Any], tv: Bool) -> Match? {
        guard let id = r["id"] as? Int else { return nil }
        let title = r[tv ? "name" : "title"] as? String ?? ""
        let orig = r[tv ? "original_name" : "original_title"] as? String
        return Match(id: id, title: title.isEmpty ? (orig ?? "?") : title, originalTitle: orig == title ? nil : orig,
                     year: year(r[tv ? "first_air_date" : "release_date"]), overview: (r["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                     backdrop: image(r["backdrop_path"]), poster: image(r["poster_path"], size: "w342"))
    }

    /// 按编号取资料 (补海报等; 不改用户选的匹配)
    static func details(id: Int, tv: Bool) async throws -> Match? {
        let d = try await get(tv ? "/tv/\(id)" : "/movie/\(id)")
        return d.isEmpty ? nil : match(d, tv: tv)
    }

    /// 手动重新匹配用: 把搜索结果都列出来让用户挑
    static func search(_ query: String, tv: Bool, year: Int?) async throws -> [Match] {
        var q = ["query": query, "include_adult": "false"]
        if let year { q[tv ? "first_air_date_year" : "year"] = String(year) }
        var r = (try await get(tv ? "/search/tv" : "/search/movie", q))["results"] as? [[String: Any]] ?? []
        if r.isEmpty, year != nil {   // 年份可能不准: 不带年份再搜一次
            q.removeValue(forKey: tv ? "first_air_date_year" : "year")
            r = (try await get(tv ? "/search/tv" : "/search/movie", q))["results"] as? [[String: Any]] ?? []
        }
        return r.compactMap { match($0, tv: tv) }
    }

    /// 片名里中英文混写 (例如 "流浪地球2 The Wandering Earth II"): 先整个搜, 再分别用中文部分和英文部分搜
    static func queries(for title: String) -> [String] {
        var out = [title]
        let isCJK: (Character) -> Bool = { $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) } }
        if title.contains(where: isCJK), title.contains(where: { $0.isASCII && $0.isLetter }) {
            // 按字符种类切开: 中文连同后面紧跟的数字算一段
            var cjk = "", latin = ""
            for ch in title {
                if isCJK(ch) || (ch.isNumber && latin.trimmingCharacters(in: .whitespaces).isEmpty) { cjk.append(ch) }
                else { latin.append(ch) }
            }
            for s in [cjk, latin].map({ $0.trimmingCharacters(in: .whitespaces) }) where s.count >= 2 { out.append(s) }
        }
        return out
    }

    static func searchMovie(_ title: String, year: Int?) async throws -> Match? {
        for q in queries(for: title) {
            for y in year.map({ [$0, nil] }) ?? [nil] {
                var query = ["query": q, "include_adult": "false"]
                if let y { query["year"] = String(y) }
                let r = (try await get("/search/movie", query))["results"] as? [[String: Any]] ?? []
                if let best = pick(r, year: year, title: q, titleKeys: ["title", "original_title"], dateKey: "release_date") {
                    return match(best, tv: false)
                }
            }
        }
        return nil
    }

    static func searchTV(_ title: String, year: Int?) async throws -> Match? {
        for q in queries(for: title) {
            let r = (try await get("/search/tv", ["query": q, "include_adult": "false"]))["results"] as? [[String: Any]] ?? []
            if let best = pick(r, year: year, title: q, titleKeys: ["name", "original_name"], dateKey: "first_air_date") {
                return match(best, tv: true)
            }
        }
        return nil
    }

    /// 结果按 TMDB 的相关度排好了; 片名完全一样的优先, 有年份时年份差一年以内的优先
    private static func pick(_ results: [[String: Any]], year: Int?, title: String, titleKeys: [String], dateKey: String) -> [String: Any]? {
        guard !results.isEmpty else { return nil }
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let t = norm(title)
        func score(_ r: [String: Any]) -> Int {
            var s = 0
            if titleKeys.contains(where: { norm(r[$0] as? String ?? "") == t }) { s += 2 }
            if let year, let y = self.year(r[dateKey]) { s += abs(y - year) <= 1 ? 3 : -3 }
            return s
        }
        // 只看前 5 个, 同分时保持 TMDB 原来的顺序。
        // 有年份但差得远、片名也不一样的 (分数 < 0) 不要: 宁可不配, 也不配错
        let best = results.prefix(5).enumerated().max { (score($0.element), -$0.offset) < (score($1.element), -$1.offset) }?.element
        return best.flatMap { score($0) >= 0 ? $0 : nil }
    }

    struct EpisodeInfo { var name: String?; var still: String?; var overview: String? }

    /// 几季的每集, 键: 季 * 10000 + 集
    static func episodes(tv id: Int, seasons: Set<Int>) async -> [Int: EpisodeInfo] {
        var eps: [Int: EpisodeInfo] = [:]
        for s in seasons {
            for (e, info) in (try? await season(tv: id, season: s)) ?? [:] { eps[s * 10000 + e] = info }
        }
        return eps
    }

    /// 一季的每集: 集号 → 标题、截图、简介
    static func season(tv id: Int, season: Int) async throws -> [Int: EpisodeInfo] {
        let d = try await get("/tv/\(id)/season/\(season)")
        var out: [Int: EpisodeInfo] = [:]
        for e in d["episodes"] as? [[String: Any]] ?? [] {
            if let n = e["episode_number"] as? Int {
                out[n] = EpisodeInfo(name: e["name"] as? String, still: image(e["still_path"]),
                                     overview: (e["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        return out
    }
}

/// 扫描完后在后台给没匹配过的本地视频找 TMDB 资料 (每部片/每部剧只搜一次)
final class TMDBMatcher {
    static let shared = TMDBMatcher(store: .shared)
    let store: LibraryStore
    private let lock = NSLock()
    private var running = false
    private var again = false
    /// 最近一次的错误 (令牌无效、连不上), 界面上提示
    private(set) var lastError: String?

    init(store: LibraryStore) { self.store = store }

    func run(status: @escaping (String?) -> Void) {
        lock.lock()
        if running { again = true; lock.unlock(); return }
        running = true
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            while true {
                lock.withLock { again = false }
                await matchPending(status: status)
                let more = lock.withLock {
                    if !again { running = false }
                    return again
                }
                if !more { break }
            }
            status(nil)
        }
    }

    /// 按已有的 TMDB 编号重新取资料: 旧版本匹配的 (没有竖版海报和每集简介), 或取资料时的语言和现在的界面语言不同
    private func backfill(status: @escaping (String?) -> Void) async {
        let items = store.itemsNeedingBackfill(language: TMDB.language)
        guard !items.isEmpty else { return }
        let groups = Dictionary(grouping: items) { "\($0.kind.rawValue)\($0.tmdbID!)" }
        var done = 0
        for (_, g) in groups {
            done += 1
            status(String(localized: "正在更新 TMDB 资料… \(done)/\(groups.count)"))
            let tv = g[0].kind == .episode
            guard let m = try? await TMDB.details(id: g[0].tmdbID!, tv: tv) else { continue }
            let eps = tv ? await TMDB.episodes(tv: m.id, seasons: Set(g.compactMap(\.season))) : [:]
            store.saveMatch(g.map(\.id), m, episodes: eps)
        }
    }

    private func matchPending(status: @escaping (String?) -> Void) async {
        guard TMDB.token != nil else { return }
        await backfill(status: status)
        let pending = store.unmatchedItems()
        guard !pending.isEmpty else { return }
        lastError = nil
        var matched = 0
        // 电影按 (片名, 年份) 分组, 剧集按剧名分组
        let movies = Dictionary(grouping: pending.filter { $0.kind == .movie }) { "\($0.searchTitle.lowercased())|\($0.year ?? 0)" }
        let shows = Dictionary(grouping: pending.filter { $0.kind == .episode }) { $0.searchTitle.lowercased() }
        let total = movies.count + shows.count
        var done = 0
        do {
            for (_, items) in movies {
                done += 1
                status(String(localized: "正在匹配 TMDB… \(done)/\(total)"))
                let first = items[0]
                if let m = try await TMDB.searchMovie(first.searchTitle, year: first.year) {
                    store.saveMatch(items.map(\.id), m, episodes: [:])
                    matched += items.count
                } else { store.markChecked(items.map(\.id)) }
            }
            for (_, items) in shows {
                done += 1
                status(String(localized: "正在匹配 TMDB… \(done)/\(total)"))
                let first = items[0]
                guard let m = try await TMDB.searchTV(first.searchTitle, year: first.year) else { store.markChecked(items.map(\.id)); continue }
                store.saveMatch(items.map(\.id), m, episodes: await TMDB.episodes(tv: m.id, seasons: Set(items.compactMap(\.season))))
                matched += items.count
            }
        } catch {
            lastError = error.localizedDescription
            print("[tmdb] \(error.localizedDescription)")
        }
        print("[tmdb] 匹配了 \(matched) / \(pending.count) 个视频")
        fflush(stdout)
    }
}
