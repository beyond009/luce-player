// TMDB (themoviedb.org): finds titles (in the UI language), backdrops, overviews, episode titles and stills for films and shows in the local library.
// Requests go straight from this Mac to TMDB (there is no backend of ours). api.tmdb.org is used: it is usually reachable from mainland China,
// while api.themoviedb.org often is not (measured 2026-12). Images come from images.tmdb.org, reachable from mainland China,
// while TLS to image.tmdb.org is cut off without a proxy (downloads try both hosts in turn).
// Token: the one the user entered in settings wins, otherwise the one built into the app (TMDBKey.swift).
// Items on servers (Jellyfin / Emby) are not matched here: the servers scrape them themselves.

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
    /// Detail language follows the UI language: Simplified Chinese uses zh-CN, Traditional Chinese zh-TW (zh-HK in Hong Kong and Macau),
    /// everything else en-US.
    /// Each item records the language of its details (items.tmdb_lang); when the UI language changes, details are refetched by the existing TMDB ID (no rematching)
    static var language: String {
        let ui = Bundle.main.preferredLocalizations.first ?? "en"
        if ui.hasPrefix("zh-Hant") { return ["HK", "MO"].contains(Locale.current.region?.identifier ?? "") ? "zh-HK" : "zh-TW" }
        return ui.hasPrefix("zh") ? "zh-CN" : "en-US"
    }
    /// Traditional Chinese translations on TMDB are thinner than Simplified ones: titles and overviews missing in them are taken from zh-CN
    static var fallbackLanguage: String? { language.hasPrefix("zh-") && language != "zh-CN" ? "zh-CN" : nil }

    /// The user's own token from settings (v4 read access token, or v3 API key)
    static var userToken: String? {
        get { UserDefaults.standard.string(forKey: "tmdbUserToken").flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: "tmdbUserToken") }
    }
    static var token: String? { userToken ?? (tmdbBuiltInToken.isEmpty ? nil : tmdbBuiltInToken) }
    /// Whether a token was built in (the open-source repository has none; self-built copies need the user's own)
    static var hasBuiltInToken: Bool { !tmdbBuiltInToken.isEmpty }
    static let apiSettingsURL = URL(string: "https://www.themoviedb.org/settings/api")!

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c)
    }()
    private static var workingHost = 0   // Last host that worked

    static func get(_ path: String, _ query: [String: String] = [:]) async throws -> [String: Any] {
        guard let token else { throw TMDBError.noToken }
        var lastError: Error = TMDBError.network("?")
        for k in 0..<apiHosts.count {
            let hi = (workingHost + k) % apiHosts.count
            var c = URLComponents(string: apiHosts[hi] + path)!
            var q = query
            q["language"] = q["language"] ?? language
            let isV3Key = !token.contains(".")   // A v3 key is 32 hex digits, a v4 token is a JWT
            if isV3Key { q["api_key"] = token }
            c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            var r = URLRequest(url: c.url!)
            if !isV3Key { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (d, resp) = try await session.data(for: r)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 { throw TMDBError.badToken }
                if code == 429 {   // Too fast: wait and retry the same host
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
                lastError = TMDBError.network(error.localizedDescription)   // Unreachable: try the next host
            }
        }
        throw lastError
    }

    static func image(_ path: Any?, size: String = "w780") -> String? {
        guard let p = path as? String, !p.isEmpty else { return nil }
        return imageBase + size + p
    }

    private static func year(_ s: Any?) -> Int? { (s as? String).flatMap { Int($0.prefix(4)) } }

    // MARK: Search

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

    /// Fetches details by ID (to fill in posters etc.; the user's chosen match is not changed)
    static func details(id: Int, tv: Bool) async throws -> Match? {
        let d = try await get(tv ? "/tv/\(id)" : "/movie/\(id)")
        return d.isEmpty ? nil : await completed(match(d, tv: tv), tv: tv)
    }

    /// Without a translation in the UI language TMDB gives the original title and an empty overview: those are taken from the fallback language.
    /// A title equal to the original also belongs to films made in that language; there the fallback gives the original title again, which changes nothing
    static func completed(_ m: Match?, tv: Bool) async -> Match? {
        guard let m, let fb = fallbackLanguage, m.overview == nil || m.originalTitle == nil,
              let d = try? await get(tv ? "/tv/\(m.id)" : "/movie/\(m.id)", ["language": fb]), let f = match(d, tv: tv) else { return m }
        var out = m
        if out.overview == nil { out.overview = f.overview }
        if out.originalTitle == nil, f.originalTitle != nil { out.title = f.title; out.originalTitle = f.originalTitle }
        return out
    }

    /// For manual rematching: lists all search results for the user to pick from
    static func search(_ query: String, tv: Bool, year: Int?) async throws -> [Match] {
        var q = ["query": query, "include_adult": "false"]
        if let year { q[tv ? "first_air_date_year" : "year"] = String(year) }
        var r = (try await get(tv ? "/search/tv" : "/search/movie", q))["results"] as? [[String: Any]] ?? []
        if r.isEmpty, year != nil {   // The year may be wrong: search again without it
            q.removeValue(forKey: tv ? "first_air_date_year" : "year")
            r = (try await get(tv ? "/search/tv" : "/search/movie", q))["results"] as? [[String: Any]] ?? []
        }
        return r.compactMap { match($0, tv: tv) }
    }

    /// Titles mixing Chinese and English (e.g. "流浪地球2 The Wandering Earth II"): search the whole title first, then the Chinese and English parts separately
    static func queries(for title: String) -> [String] {
        var out = [title]
        let isCJK: (Character) -> Bool = { $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) } }
        if title.contains(where: isCJK), title.contains(where: { $0.isASCII && $0.isLetter }) {
            // Split by script: Chinese together with digits right after it counts as one part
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
                    return await completed(match(best, tv: false), tv: false)
                }
            }
        }
        return nil
    }

    static func searchTV(_ title: String, year: Int?) async throws -> Match? {
        for q in queries(for: title) {
            let r = (try await get("/search/tv", ["query": q, "include_adult": "false"]))["results"] as? [[String: Any]] ?? []
            if let best = pick(r, year: year, title: q, titleKeys: ["name", "original_name"], dateKey: "first_air_date") {
                return await completed(match(best, tv: true), tv: true)
            }
        }
        return nil
    }

    /// Results come in TMDB's relevance order; exact title matches go first, and with a year, those within a year of it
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
        // Only the first 5 are considered; ties keep TMDB's order.
        // With a year, results far off it and with a different title (score < 0) are rejected: better no match than a wrong one
        let best = results.prefix(5).enumerated().max { (score($0.element), -$0.offset) < (score($1.element), -$1.offset) }?.element
        return best.flatMap { score($0) >= 0 ? $0 : nil }
    }

    struct EpisodeInfo { var name: String?; var still: String?; var overview: String? }

    /// Episodes of several seasons, key: season * 10000 + episode
    static func episodes(tv id: Int, seasons: Set<Int>) async -> [Int: EpisodeInfo] {
        var eps: [Int: EpisodeInfo] = [:]
        for s in seasons {
            for (e, info) in (try? await season(tv: id, season: s)) ?? [:] { eps[s * 10000 + e] = info }
        }
        return eps
    }

    /// Episodes of one season: episode number → title, still, overview.
    /// Untranslated episodes come with a placeholder title ("第 3 集", "Episode 3") and no overview: those are taken from the fallback language
    static func season(tv id: Int, season: Int) async throws -> [Int: EpisodeInfo] {
        var out = try await episodeList(tv: id, season: season, language: nil)
        if let fb = fallbackLanguage, out.values.contains(where: { $0.overview == nil || isPlaceholder($0.name) }),
           let more = try? await episodeList(tv: id, season: season, language: fb) {
            for (n, f) in more {
                guard var e = out[n] else { continue }
                if e.overview == nil { e.overview = f.overview }
                if isPlaceholder(e.name), !isPlaceholder(f.name) { e.name = f.name }
                out[n] = e
            }
        }
        return out
    }

    private static func episodeList(tv id: Int, season: Int, language: String?) async throws -> [Int: EpisodeInfo] {
        let d = try await get("/tv/\(id)/season/\(season)", language.map { ["language": $0] } ?? [:])
        var out: [Int: EpisodeInfo] = [:]
        for e in d["episodes"] as? [[String: Any]] ?? [] {
            if let n = e["episode_number"] as? Int {
                out[n] = EpisodeInfo(name: e["name"] as? String, still: image(e["still_path"]),
                                     overview: (e["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        return out
    }

    /// TMDB's stand-in for an episode title it has no translation for
    static func isPlaceholder(_ name: String?) -> Bool {
        guard let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return true }
        return n.range(of: #"^(第\s*\d+\s*集|Episode\s+\d+)$"#, options: .regularExpression) != nil
    }
}

/// After a scan, looks up TMDB details in the background for local items not yet matched (one search per film / show)
final class TMDBMatcher {
    static let shared = TMDBMatcher(store: .shared)
    let store: LibraryStore
    private let lock = NSLock()
    private var running = false
    private var again = false
    /// The last error (invalid token, unreachable), shown in the UI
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

    /// Refetches details by the existing TMDB ID: items matched by older versions (no portrait poster or episode overviews), or whose detail language differs from the current UI language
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
        // Films grouped by (title, year), episodes by show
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
