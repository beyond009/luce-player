// Jellyfin / Emby servers (the APIs are largely the same: Jellyfin forked from Emby).
// Log in for a token; syncing stores the server's films and shows (with the server's scraped titles, images and watch state) in the local library;
// playback streams the original file directly (/Videos/{id}/stream?static=true), no transcoding, so Dolby Vision / HDR reach the player as they are;
// progress is reported to the server on a timer so viewing can continue on other devices.
// The token is kept in the keychain (Keychain.swift), never the password.

import AppKit
import Foundation

struct ServerAccount: Codable, Equatable {
    var kind: String               // "jellyfin" / "emby"
    var url: String                // Server address without a trailing slash (Emby may include /emby)
    var serverName: String
    var serverID: String
    var userID: String
    var userName: String
    /// Access token. Kept in the keychain (Keychain.swift), not in the JSON stored in the library database
    var token: String

    var kindName: String { kind == "emby" ? "Emby" : "Jellyfin" }
    var baseURL: URL? { URL(string: url) }
    var keychainAccount: String { "\(kind)/\(serverID)/\(userID)" }

    init(kind: String, url: String, serverName: String, serverID: String, userID: String, userName: String, token: String) {
        self.kind = kind; self.url = url; self.serverName = serverName
        self.serverID = serverID; self.userID = userID; self.userName = userName; self.token = token
    }

    private enum CodingKeys: String, CodingKey { case kind, url, serverName, serverID, userID, userName, token }

    /// A token in the JSON (libraries from before 0.1.5) is read so it can be moved to the keychain;
    /// otherwise it comes from the keychain.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        url = try c.decode(String.self, forKey: .url)
        serverName = try c.decode(String.self, forKey: .serverName)
        serverID = try c.decode(String.self, forKey: .serverID)
        userID = try c.decode(String.self, forKey: .userID)
        userName = try c.decode(String.self, forKey: .userName)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        legacyToken = !token.isEmpty
        if token.isEmpty { token = Keychain.get(keychainAccount) ?? "" }
    }

    /// The token was found in the stored JSON (old library), not in the keychain
    private(set) var legacyToken = false

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(url, forKey: .url)
        try c.encode(serverName, forKey: .serverName)
        try c.encode(serverID, forKey: .serverID)
        try c.encode(userID, forKey: .userID)
        try c.encode(userName, forKey: .userName)
    }

    static func == (a: ServerAccount, b: ServerAccount) -> Bool {
        a.kind == b.kind && a.url == b.url && a.serverName == b.serverName && a.serverID == b.serverID
            && a.userID == b.userID && a.userName == b.userName && a.token == b.token
    }
}

/// One video on a server (a film or an episode)
struct RemoteItem {
    var id: String
    var kind: ParsedName.Kind
    var title: String              // Film title; for episodes the show title
    var episodeName: String?
    var year: Int?
    var season: Int?, episode: Int?, endEpisode: Int?
    var duration: Double?
    var width: Int?, height: Int?
    var codec: String?, hdr: String?, dv: String?, audio: String?
    var fileName: String?
    var image: String?             // Image path relative to the server address
    var seriesImage: String?
    var poster: String?            // Portrait: the film's own; episodes use the show's
    var overview: String?          // Film overview, or this episode's
    var addedAt: Double
    var position: Double
    var watched: Bool
    var playedAt: Double?
}

enum MediaServerError: LocalizedError {
    case badAddress, notAServer, unauthorized, http(Int), network(String)
    var errorDescription: String? {
        switch self {
        case .badAddress: return String(localized: "地址不对")
        case .notAServer: return String(localized: "这个地址不是 Jellyfin 或 Emby 服务器")
        case .unauthorized: return String(localized: "用户名或密码不对")
        case .http(let c): return String(localized: "服务器返回错误 \(c)")
        case .network(let m): return m
        }
    }
}

enum MediaServer {
    static let clientName = "Luce"
    static var clientVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1" }

    /// This Mac's device ID as shown in the server dashboard (random, kept in preferences)
    static var deviceID: String {
        if let s = UserDefaults.standard.string(forKey: "serverDeviceID") { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: "serverDeviceID")
        return s
    }

    private static func authHeader(token: String?) -> String {
        let device = Host.current().localizedName ?? "Mac"
        func q(_ s: String) -> String { s.replacingOccurrences(of: "\"", with: "'") }
        var h = "MediaBrowser Client=\"\(clientName)\", Device=\"\(q(device))\", DeviceId=\"\(deviceID)\", Version=\"\(clientVersion)\""
        if let token { h += ", Token=\"\(token)\"" }
        return h
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    // MARK: Requests

    private static func request(_ base: String, _ path: String, token: String?, method: String = "GET",
                                query: [String: String] = [:], body: Any? = nil) async throws -> Data {
        guard var c = URLComponents(string: base + "/" + path) else { throw MediaServerError.badAddress }
        if !query.isEmpty { c.queryItems = (c.queryItems ?? []) + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let u = c.url else { throw MediaServerError.badAddress }
        var r = URLRequest(url: u)
        r.httpMethod = method
        let auth = authHeader(token: token)
        r.setValue(auth, forHTTPHeaderField: "Authorization")          // Jellyfin
        r.setValue(auth, forHTTPHeaderField: "X-Emby-Authorization")   // Emby
        if let token { r.setValue(token, forHTTPHeaderField: "X-Emby-Token") }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: r) }
        catch {
            let host = u.host.map { $0 + (u.port.map { ":\($0)" } ?? "") } ?? base
            throw MediaServerError.network(String(localized: "连不上 \(host) (\(error.localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "。."))))"))
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw MediaServerError.unauthorized }
        guard (200..<300).contains(code) else { throw MediaServerError.http(code) }
        return data
    }

    private static func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

    // MARK: Login

    /// The address may omit http:// and the port (default 8096)
    static func normalize(_ address: String) -> [String] {
        var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.isEmpty { return [] }
        if !s.contains("://") {
            let hostPart = s.split(separator: "/").first.map(String.init) ?? s
            let hasPort = hostPart.range(of: #":\d+$"#, options: .regularExpression) != nil
            s = "http://" + (hasPort ? s : s.replacingOccurrences(of: hostPart, with: hostPart + ":8096", options: .anchored))
        }
        guard URL(string: s)?.host != nil else { return [] }
        // Emby's API is also under /emby (some reverse proxies forward only that)
        return s.hasSuffix("/emby") ? [s] : [s, s + "/emby"]
    }

    static func connect(address: String, user: String, password: String) async throws -> ServerAccount {
        let bases = normalize(address)
        guard !bases.isEmpty else { throw MediaServerError.badAddress }
        var lastError: Error = MediaServerError.notAServer
        for base in bases {
            let info: [String: Any]
            do { info = json(try await request(base, "System/Info/Public", token: nil)) }
            catch MediaServerError.http { lastError = MediaServerError.notAServer; continue }   // Something answers, but it is not a media server
            catch { if case MediaServerError.notAServer = lastError { lastError = error }; continue }
            guard let sid = info["Id"] as? String else { lastError = MediaServerError.notAServer; continue }
            let product = (info["ProductName"] as? String ?? "").lowercased()
            let kind = product.contains("jellyfin") ? "jellyfin" : "emby"   // Emby does not return ProductName
            let auth = json(try await request(base, "Users/AuthenticateByName", token: nil, method: "POST",
                                              body: ["Username": user, "Pw": password]))
            guard let token = auth["AccessToken"] as? String, let u = auth["User"] as? [String: Any], let uid = u["Id"] as? String else {
                throw MediaServerError.unauthorized
            }
            return ServerAccount(kind: kind, url: base, serverName: info["ServerName"] as? String ?? (URL(string: base)?.host ?? base),
                                 serverID: sid, userID: uid, userName: u["Name"] as? String ?? user, token: token)
        }
        throw lastError
    }

    static func logout(_ a: ServerAccount) {
        Keychain.delete(a.keychainAccount)
        Task { _ = try? await request(a.url, "Sessions/Logout", token: a.token, method: "POST") }
    }

    // MARK: Sync

    /// All films and shows on the server (fetched in pages)
    static func fetchItems(_ a: ServerAccount) async throws -> [RemoteItem] {
        var out: [RemoteItem] = []
        var start = 0
        let page = 400
        while true {
            let d = json(try await request(a.url, "Users/\(a.userID)/Items", token: a.token, query: [
                "IncludeItemTypes": "Movie,Episode", "Recursive": "true", "StartIndex": String(start), "Limit": String(page),
                "Fields": "MediaSources,DateCreated,Path,ProductionYear,ParentId,ProviderIds,Overview", "EnableImageTypes": "Primary,Backdrop,Thumb",
                "SortBy": "SortName", "IsMissing": "false", "LocationTypes": "FileSystem",
            ]))
            let list = d["Items"] as? [[String: Any]] ?? []
            out += list.compactMap { parse($0) }
            start += list.count
            let total = d["TotalRecordCount"] as? Int ?? start
            if list.isEmpty || start >= total { break }
        }
        return out
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static func date(_ s: Any?) -> Double? {
        guard var s = s as? String else { return nil }
        // The server's fractional seconds have 7 digits; ISO8601DateFormatter accepts only 3
        if let r = s.range(of: #"\.\d+"#, options: .regularExpression) { s.replaceSubrange(r, with: "." + s[r].dropFirst().prefix(3)) }
        return (iso.date(from: s) ?? ISO8601DateFormatter().date(from: s))?.timeIntervalSince1970
    }

    static func parse(_ j: [String: Any]) -> RemoteItem? {
        guard let id = j["Id"] as? String, let type = j["Type"] as? String else { return nil }
        let isEpisode = type == "Episode"
        let ud = j["UserData"] as? [String: Any] ?? [:]
        var r = RemoteItem(id: id, kind: isEpisode ? .episode : .movie,
                           title: (isEpisode ? j["SeriesName"] as? String : nil) ?? j["Name"] as? String ?? "?",
                           episodeName: isEpisode ? j["Name"] as? String : nil,
                           year: j["ProductionYear"] as? Int,
                           season: isEpisode ? j["ParentIndexNumber"] as? Int : nil,
                           episode: isEpisode ? j["IndexNumber"] as? Int : nil,
                           endEpisode: isEpisode ? j["IndexNumberEnd"] as? Int : nil,
                           duration: (j["RunTimeTicks"] as? Double).map { $0 / 1e7 },
                           addedAt: date(j["DateCreated"]) ?? Date().timeIntervalSince1970,
                           position: ((ud["PlaybackPositionTicks"] as? Double) ?? 0) / 1e7,
                           watched: ud["Played"] as? Bool ?? false,
                           playedAt: date(ud["LastPlayedDate"]))
        // Items the server did not identify (no TMDB or other ID, title is the file name) or episodes without numbers: filled in by our own file-name parsing
        r.overview = (j["Overview"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let p = j["Path"] as? String {
            r.fileName = (p as NSString).lastPathComponent
            let identified = !((j["ProviderIds"] as? [String: Any]) ?? [:]).isEmpty
            let ours = NameParser.parse(path: p)
            if isEpisode {
                if r.episode == nil, ours.kind == .episode {
                    r.season = ours.season ?? r.season; r.episode = ours.episode; r.endEpisode = ours.endEpisode
                }
                if r.episodeName == r.fileName.map({ ($0 as NSString).deletingPathExtension }) { r.episodeName = nil }
            } else if !identified {
                r.title = ours.title
                r.year = ours.year ?? r.year
            }
        }
        if isEpisode, r.season == nil { r.season = 1 }

        // Images: cards are 16:9; films prefer landscape (Thumb / backdrop), episodes use their own still
        let tags = j["ImageTags"] as? [String: String] ?? [:]
        let backdrops = j["BackdropImageTags"] as? [String] ?? []
        if isEpisode {
            if let t = tags["Primary"] { r.image = "Items/\(id)/Images/Primary?tag=\(t)" }
            if let sid = j["SeriesId"] as? String {
                if let t = j["SeriesThumbImageTag"] as? String { r.seriesImage = "Items/\(sid)/Images/Thumb?tag=\(t)" }
                else if let pb = j["ParentBackdropImageTags"] as? [String], let t = pb.first, let pid = j["ParentBackdropItemId"] as? String {
                    r.seriesImage = "Items/\(pid)/Images/Backdrop/0?tag=\(t)"
                } else if let t = j["SeriesPrimaryImageTag"] as? String { r.seriesImage = "Items/\(sid)/Images/Primary?tag=\(t)" }
            }
        }
        if isEpisode, let sid = j["SeriesId"] as? String, let t = j["SeriesPrimaryImageTag"] as? String { r.poster = "Items/\(sid)/Images/Primary?tag=\(t)" }
        if !isEpisode, let t = tags["Primary"] { r.poster = "Items/\(id)/Images/Primary?tag=\(t)" }
        if !isEpisode {
            if let t = tags["Thumb"] { r.image = "Items/\(id)/Images/Thumb?tag=\(t)" }
            else if let t = backdrops.first { r.image = "Items/\(id)/Images/Backdrop/0?tag=\(t)" }
            else if let t = tags["Primary"] { r.image = "Items/\(id)/Images/Primary?tag=\(t)" }
        }

        // Specs: the first version's video stream and first audio track
        let sources = j["MediaSources"] as? [[String: Any]] ?? []
        let streams = sources.first?["MediaStreams"] as? [[String: Any]] ?? j["MediaStreams"] as? [[String: Any]] ?? []
        if let v = streams.first(where: { $0["Type"] as? String == "Video" }) {
            r.width = v["Width"] as? Int
            r.height = v["Height"] as? Int
            r.codec = (v["Codec"] as? String)?.lowercased()
            (r.hdr, r.dv) = videoRange(v)
        }
        if let a = streams.first(where: { $0["Type"] as? String == "Audio" }) {
            r.audio = [(a["Codec"] as? String)?.lowercased(), (a["Channels"] as? Int).map { "\($0)ch" }].compactMap { $0 }.joined(separator: " ")
        }
        return r
    }

    /// HDR type: Jellyfin gives VideoRangeType (DOVI / HDR10 / HLG …) and DvProfile;
    /// Emby gives ExtendedVideoType / ExtendedVideoSubType (DolbyVision / DoviProfile81 …)
    static func videoRange(_ v: [String: Any]) -> (String?, String?) {
        var dv: String?
        if let p = v["DvProfile"] as? Int {
            dv = "P\(p)" + ((v["DvBlSignalCompatibilityId"] as? Int).map { ".\($0)" } ?? "")
        } else if let sub = v["ExtendedVideoSubType"] as? String, let r = sub.range(of: #"DoviProfile(\d)(\d)?"#, options: .regularExpression) {
            let digits = sub[r].dropFirst("DoviProfile".count)
            dv = "P" + digits.prefix(1) + (digits.count > 1 ? "." + digits.dropFirst() : "")
        }
        let rangeType = ((v["VideoRangeType"] as? String) ?? (v["ExtendedVideoType"] as? String) ?? "").lowercased()
        let range = (v["VideoRange"] as? String ?? "").lowercased()
        let transfer = (v["ColorTransfer"] as? String ?? "").lowercased()
        if dv != nil || rangeType.hasPrefix("dovi") || rangeType.contains("dolby") { return ("DV", dv) }
        if rangeType.contains("hlg") || rangeType.contains("hyperlog") || transfer.contains("arib-std-b67") { return ("HLG", nil) }
        if rangeType.contains("hdr") || range.contains("hdr") || transfer.contains("2084") { return ("HDR10", nil) }
        return ("SDR", nil)
    }

    // MARK: Playback

    /// Direct stream of the original file (supports Range, so the player can seek freely). Without MediaSourceId it is the default version (Emby's version IDs differ from item IDs, e.g. mediasource_12)
    /// sourceID: one version of a multi-version item (nil = the default version)
    static func streamURL(_ a: ServerAccount, itemID: String, sourceID: String? = nil) -> URL? {
        var c = URLComponents(string: "\(a.url)/Videos/\(itemID)/stream")
        c?.queryItems = [URLQueryItem(name: "static", value: "true"), URLQueryItem(name: "DeviceId", value: deviceID), URLQueryItem(name: a.kind == "emby" ? "api_key" : "ApiKey", value: a.token)]   // Jellyfin 10.11+ accepts only ApiKey
        if let sourceID { c?.queryItems?.append(URLQueryItem(name: "MediaSourceId", value: sourceID)) }
        return c?.url
    }

    /// The version name already says the resolution ("2160p", "4K UHD"): do not repeat it
    static func namesResolution(_ name: String) -> Bool {
        name.range(of: #"(?i)\b(\d{3,4}p|[48]k|uhd)\b"#, options: .regularExpression) != nil
    }

    /// One version of an item (the server's media sources: "4K", "1080p" …)
    struct MediaVersion: Identifiable, Hashable {
        let id: String
        let label: String
    }

    /// The item's versions, in the server's order (the first is the default). One entry for an ordinary item.
    static func versions(_ a: ServerAccount, itemID: String) async throws -> [MediaVersion] {
        let j = json(try await request(a.url, "Users/\(a.userID)/Items/\(itemID)", token: a.token))
        let sources = j["MediaSources"] as? [[String: Any]] ?? []
        return sources.compactMap { src -> MediaVersion? in
            guard let id = src["Id"] as? String else { return nil }
            let streams = src["MediaStreams"] as? [[String: Any]] ?? []
            var spec: [String] = []
            if let v = streams.first(where: { $0["Type"] as? String == "Video" }) {
                if let w = v["Width"] as? Int, let h = v["Height"] as? Int, !Self.namesResolution(src["Name"] as? String ?? "") {
                    spec.append(w >= 3800 || h >= 2100 ? "4K" : "\(h)p")
                }
                let (range, dv) = videoRange(v)
                if let range, range != "SDR" { spec.append(range == "DV" ? "DV" + (dv.map { " " + $0 } ?? "") : range) }
            }
            if let size = src["Size"] as? Int64 ?? (src["Size"] as? Int).map(Int64.init) {
                spec.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
            let name = (src["Name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let label = [name, spec.joined(separator: " · ")].filter { !$0.isEmpty }.joined(separator: " — ")
            return MediaVersion(id: id, label: label.isEmpty ? id : label)
        }
    }

    /// A subtitle file stored next to the video on the server (not embedded in it)
    struct ExternalSub {
        let index: Int
        let format: String       // file extension to ask for: srt / ass / ssa / vtt / sup
        let language: String     // ISO 639-2 as the server gives it ("chi", "eng"), may be empty
        let title: String        // the server's display title
        let forced: Bool
    }

    static func externalSubtitleFormat(codec: String) -> String {
        switch codec.lowercased() {
        case "subrip", "srt": return "srt"
        case "ass": return "ass"
        case "ssa": return "ssa"
        case "webvtt", "vtt": return "vtt"
        case "pgssub", "pgs", "sup": return "sup"
        default: return "srt"   // other text formats: the server converts them
        }
    }

    /// External subtitle streams of an item, from the first media source. The media source ID is needed to download them.
    static func externalSubtitles(_ a: ServerAccount, itemID: String, sourceID: String? = nil) async throws -> (sourceID: String, subs: [ExternalSub]) {
        let j = json(try await request(a.url, "Users/\(a.userID)/Items/\(itemID)", token: a.token))
        let sources = j["MediaSources"] as? [[String: Any]] ?? []
        let source = sources.first { sourceID != nil && $0["Id"] as? String == sourceID } ?? sources.first
        let streams = source?["MediaStreams"] as? [[String: Any]] ?? []
        let subs = streams.compactMap { s -> ExternalSub? in
            guard s["Type"] as? String == "Subtitle", s["IsExternal"] as? Bool == true, let idx = s["Index"] as? Int else { return nil }
            return ExternalSub(index: idx, format: externalSubtitleFormat(codec: s["Codec"] as? String ?? ""),
                               language: s["Language"] as? String ?? "", title: s["DisplayTitle"] as? String ?? s["Title"] as? String ?? "",
                               forced: s["IsForced"] as? Bool ?? false)
        }
        return (source?["Id"] as? String ?? itemID, subs)
    }

    static func downloadSubtitle(_ a: ServerAccount, itemID: String, sourceID: String, sub: ExternalSub) async throws -> Data {
        try await request(a.url, "Videos/\(itemID)/\(sourceID)/Subtitles/\(sub.index)/Stream.\(sub.format)", token: a.token)
    }

    struct ServerSegmentLookup {
        var segments: [MediaSegment] = []
        var tmdbID: Int?
        var season: Int?
        var episode: Int?
        var isMovie = false
    }

    private static func parseTmdbID(_ j: [String: Any]) -> Int? {
        guard let raw = (j["ProviderIds"] as? [String: Any])?["Tmdb"] else { return nil }
        if let n = raw as? Int { return n }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    /// Fetches Jellyfin 10.10+ MediaSegments or Emby chapter markers, plus TMDB metadata for optional online fallback.
    static func mediaSegments(_ a: ServerAccount, itemID: String, duration: Double) async -> ServerSegmentLookup {
        var result = ServerSegmentLookup()
        if let data = try? await request(a.url, "MediaSegments/\(itemID)", token: a.token) {
            result.segments = MediaSegments.fromJellyfin(json(data), duration: duration)
        }
        let hasIntro = result.segments.contains { $0.kind == .intro }
        let hasOutro = result.segments.contains { $0.kind == .outro }
        guard !hasIntro || !hasOutro else { return result }

        guard let itemData = try? await request(a.url, "Users/\(a.userID)/Items/\(itemID)", token: a.token) else {
            return result
        }
        let j = json(itemData)
        if result.segments.isEmpty, let chapters = j["Chapters"] as? [[String: Any]] {
            result.segments = MediaSegments.fromEmbyChapters(chapters, duration: duration)
        }
        let needsOnline = Prefs.skipSegmentsOnline
            && (!result.segments.contains { $0.kind == .intro } || !result.segments.contains { $0.kind == .outro })
        guard needsOnline else { return result }

        result.isMovie = (j["Type"] as? String) == "Movie"
        result.season = j["ParentIndexNumber"] as? Int
        result.episode = j["IndexNumber"] as? Int
        if result.isMovie {
            result.tmdbID = parseTmdbID(j)
        } else if let seriesID = j["SeriesId"] as? String,
                  let sData = try? await request(a.url, "Users/\(a.userID)/Items/\(seriesID)", token: a.token) {
            // TheIntroDB requires the series TMDB ID, not the episode's own TMDB ID.
            result.tmdbID = parseTmdbID(json(sData))
        }
        return result
    }

    static func imageURL(_ a: ServerAccount, path: String, maxWidth: Int = 640) -> URL? {
        URL(string: "\(a.url)/\(path)&maxWidth=\(maxWidth)&quality=85")
    }

    static func setPlayed(_ a: ServerAccount, itemID: String, _ played: Bool) async {
        _ = try? await request(a.url, "Users/\(a.userID)/PlayedItems/\(itemID)", token: a.token, method: played ? "POST" : "DELETE")
    }

    static func report(_ a: ServerAccount, _ what: String, itemID: String, sourceID: String? = nil, sessionID: String, position: Double, paused: Bool = false) async {
        let path = what == "start" ? "Sessions/Playing" : what == "stop" ? "Sessions/Playing/Stopped" : "Sessions/Playing/Progress"
        var body: [String: Any] = [
            "ItemId": itemID, "PlaySessionId": sessionID, "PositionTicks": Int64(position * 1e7),
            "IsPaused": paused, "CanSeek": true, "PlayMethod": "DirectStream",
        ]
        if let sourceID { body["MediaSourceId"] = sourceID }
        _ = try? await request(a.url, path, token: a.token, method: "POST", body: body)
    }
}

/// Server items being played: the player only knows a network address; this records which server item it belongs to,
/// and passes progress (ResumeStore.save, every 5 seconds) on to the library and the server.
final class RemotePlayback {
    static let shared = RemotePlayback()

    private struct Entry {
        let account: ServerAccount
        let itemID: String
        let path: String           // The library item
        let title: String
        var sourceID: String? = nil   // the version being played (multi-version items)
        let sessionID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var started = false
        var finished = false
        var lastReport = 0.0
        var lastPosition = 0.0
    }
    private var entries: [String: Entry] = [:]   // By playback URL
    private var current: String?
    private let lock = NSLock()

    func register(url: URL, account: ServerAccount, itemID: String, path: String, title: String, sourceID: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        entries[url.absoluteString] = Entry(account: account, itemID: itemID, path: path, title: title, sourceID: sourceID)
    }

    /// Downloads the item's external subtitles from the server into a temporary folder.
    /// File names carry the language ("stream.chi.2.srt") so the usual language matching applies.
    /// Returns (file, display name) pairs; empty when there are none or the server cannot be reached.
    func externalSubtitles(for url: URL) async -> [(URL, String)] {
        guard let e = entry(url), let list = try? await MediaServer.externalSubtitles(e.account, itemID: e.itemID, sourceID: e.sourceID), !list.subs.isEmpty else { return [] }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LuceServerSubs/\(e.itemID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [(URL, String)] = []
        for s in list.subs {
            guard let data = try? await MediaServer.downloadSubtitle(e.account, itemID: e.itemID, sourceID: list.sourceID, sub: s),
                  !data.isEmpty else { continue }
            let tags = [s.language.isEmpty ? nil : s.language.lowercased(), s.forced ? "forced" : nil, String(s.index)].compactMap { $0 }
            let f = dir.appendingPathComponent("stream." + tags.joined(separator: ".") + "." + s.format)
            guard (try? data.write(to: f)) != nil else { continue }
            let name = (s.title.isEmpty ? f.lastPathComponent : s.title) + String(localized: " (服务器)")
            out.append((f, name))
        }
        return out
    }

    func mediaSegments(for url: URL, duration: Double) async -> MediaServer.ServerSegmentLookup {
        guard let e = entry(url) else { return MediaServer.ServerSegmentLookup() }
        return await MediaServer.mediaSegments(e.account, itemID: e.itemID, duration: duration)
    }

    private func entry(_ url: URL) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[url.absoluteString]
    }

    func isRemote(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[url.absoluteString] != nil
    }

    /// Library item (path) for a playback URL
    func libraryPath(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return entries[url.absoluteString]?.path
    }

    func title(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return entries[url.absoluteString]?.title
    }

    /// true means it is a server item (handled; do not also save it as an ordinary resume point)
    func save(url: URL, position t: Double, duration: Double) -> Bool {
        let key = url.absoluteString
        lock.lock()
        guard var e = entries[key] else { lock.unlock(); return false }
        var stopPrevious: Entry?
        if current != key {
            if let c = current, let p = entries[c], p.started { stopPrevious = p }
            current = key
        }
        let now = Date().timeIntervalSince1970
        let done = duration > 0 && (t > duration - 30 || t / duration > 0.95)
        let first = !e.started
        let finishNow = done && !e.finished
        let due = first || finishNow || (!e.finished && now - e.lastReport >= 10)
        if due { e.started = true; e.lastReport = now }
        if finishNow { e.finished = true }
        e.lastPosition = t
        entries[key] = e
        lock.unlock()

        LibraryStore.shared.recordProgress(path: e.path, position: t, duration: duration)
        if let p = stopPrevious {
            Task { await MediaServer.report(p.account, "stop", itemID: p.itemID, sourceID: p.sourceID, sessionID: p.sessionID, position: p.lastPosition) }
        }
        guard due else { return true }
        Task {
            await MediaServer.report(e.account, first ? "start" : "progress", itemID: e.itemID, sourceID: e.sourceID, sessionID: e.sessionID, position: t)
            if finishNow {
                await MediaServer.report(e.account, "stop", itemID: e.itemID, sourceID: e.sourceID, sessionID: e.sessionID, position: t)
                await MediaServer.setPlayed(e.account, itemID: e.itemID, true)
            }
        }
        return true
    }
}

/// Waits synchronously on a background thread for an async call (the scan queue is a plain thread). Not for the main thread
func blockingAwait<T>(_ body: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
    let box = ResultBox<T>()
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.r = .success(try await body()) } catch { box.r = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return box.r!
}

private final class ResultBox<T>: @unchecked Sendable { var r: Result<T, Error>? }
