// Library data: SQLite at ~/Library/Application Support/Luce/library.sqlite, cover frames in thumbs/ in the same folder.
// All database work runs synchronously on one serial queue and may be called from any thread.

import Foundation

struct LibraryFolder: Identifiable, Equatable {
    let id: Int
    var path: String               // Servers: server:<server ID>/<user ID>
    var remountURL: String?        // Network shares: for remounting when not mounted (smb://server/share)
    var lastScan: Double?
    var server: ServerAccount?     // Jellyfin / Emby server account
    var name: String { server.map { $0.serverName } ?? (path as NSString).lastPathComponent }
    var isServer: Bool { server != nil }
}

struct MediaItem: Identifiable, Equatable {
    let id: Int
    var folderID: Int
    var path: String
    var size: Int
    var kind: ParsedName.Kind
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var endEpisode: Int?
    var duration: Double?
    var width: Int?
    var height: Int?
    var codec: String?
    var hdr: String?               // DV / HDR10 / HLG / SDR
    var dvProfile: String?         // P8.1 etc.
    var audio: String?             // First audio track, e.g. "truehd 8ch"
    var thumb: String?             // File name under thumbs/
    var probed: Bool
    var probeError: String?
    var addedAt: Double
    var missing: Bool
    var position: Double           // Where viewing stopped (seconds), 0 = not started or finished
    var watched: Bool
    var playedAt: Double?
    // Item on a server
    var remoteID: String?
    var episodeName: String?
    var image: String?             // Server image path (relative to the server address)
    var seriesImage: String?
    var remoteFileName: String?
    // TMDB
    var tmdbID: Int?
    var overview: String?
    var parsedTitle: String?       // Title parsed from the file name before matching (title is replaced by TMDB's)
    var episodeOverview: String?
    var poster: String?            // Portrait poster (full TMDB URL, or server image path)
    var searchTitle: String { parsedTitle ?? title }

    var isRemote: Bool { remoteID != nil }
    var url: URL { URL(fileURLWithPath: path) }   // Meaningful for local files only
    var fileName: String { remoteFileName ?? (path as NSString).lastPathComponent }
    /// Key grouping episodes by show
    /// Shows on a server are kept apart per server (not mixed with local shows of the same name)
    var showKey: String {
        if isRemote { return "\(folderID)|\(title.lowercased())" }
        if let tmdbID { return "tmdb\(tmdbID)" }
        return title.lowercased()
    }

    var episodeLabel: String? {
        guard let season, let episode else { return nil }
        var s = String(format: "S%02dE%02d", season, episode)
        if let endEpisode { s += String(format: "-E%02d", endEpisode) }
        return s
    }

    var resolutionLabel: String? {
        guard let width, let height else { return nil }
        if width >= 3200 || height >= 2000 { return "4K" }
        if width >= 1800 || height >= 1000 { return "1080p" }
        if width >= 1200 || height >= 700 { return "720p" }
        return "SD"
    }

    var progress: Double? {
        guard let duration, duration > 0, position > 0 else { return nil }
        return min(1, position / duration)
    }
}

final class LibraryStore {
    static let shared: LibraryStore = {
        let dir = LibraryStore.defaultDirectory
        do { return try LibraryStore(directory: dir) } catch {
            // A damaged database must not crash the app on every launch: keep the file as a backup and start a fresh library
            NSLog("[library] cannot open database: \(error)")
            let fm = FileManager.default
            let stamp = Int(Date().timeIntervalSince1970)
            for suffix in ["", "-wal", "-shm"] {
                let f = dir.appendingPathComponent("library.sqlite" + suffix)
                if fm.fileExists(atPath: f.path) {
                    try? fm.moveItem(at: f, to: dir.appendingPathComponent("library.sqlite\(suffix).broken-\(stamp)"))
                }
            }
            if let s = try? LibraryStore(directory: dir) {
                s.recoveredFromError = "\(error)"
                return s
            }
            // Directory not writable either: run with a throwaway library in the temporary folder
            let tmp = fm.temporaryDirectory.appendingPathComponent("Luce-library-\(stamp)", isDirectory: true)
            do {
                let s = try LibraryStore(directory: tmp)
                s.recoveredFromError = "\(error)"
                return s
            } catch { fatalError("Library database unavailable: \(error)") }
        }
    }()
    /// Set when the library database could not be opened at launch and a fresh one was started (the old file is kept as library.sqlite.broken-*)
    private(set) var recoveredFromError: String?

    /// Tests point LUCE_LIBRARY_DIR at another folder so the real library is untouched
    static var defaultDirectory: URL {
        if let d = ProcessInfo.processInfo.environment["LUCE_LIBRARY_DIR"] { return URL(fileURLWithPath: d, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Luce", isDirectory: true)
    }

    let directory: URL
    let thumbsDirectory: URL
    private let db: SQLiteDB
    private let queue = DispatchQueue(label: "library.db")
    /// Posted (on the main thread) when data changes
    static let didChange = Notification.Name("LibraryStoreDidChange")

    init(directory: URL) throws {
        self.directory = directory
        thumbsDirectory = directory.appendingPathComponent("thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbsDirectory, withIntermediateDirectories: true)
        db = try SQLiteDB(path: directory.appendingPathComponent("library.sqlite").path)
        try migrate()
    }

    private func migrate() throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS folders(
                id INTEGER PRIMARY KEY,
                path TEXT UNIQUE NOT NULL,
                remount_url TEXT,
                added_at REAL NOT NULL,
                last_scan REAL);
            CREATE TABLE IF NOT EXISTS items(
                id INTEGER PRIMARY KEY,
                folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
                path TEXT UNIQUE NOT NULL,
                size INTEGER NOT NULL DEFAULT 0,
                mtime REAL NOT NULL DEFAULT 0,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                year INTEGER, season INTEGER, episode INTEGER, end_episode INTEGER,
                duration REAL, width INTEGER, height INTEGER, codec TEXT, hdr TEXT, dv TEXT, audio TEXT,
                thumb TEXT,
                probed INTEGER NOT NULL DEFAULT 0,
                probe_error TEXT,
                added_at REAL NOT NULL,
                missing INTEGER NOT NULL DEFAULT 0,
                position REAL NOT NULL DEFAULT 0,
                watched INTEGER NOT NULL DEFAULT 0,
                played_at REAL,
                user_edited INTEGER NOT NULL DEFAULT 0);
            CREATE INDEX IF NOT EXISTS items_folder ON items(folder_id);
            CREATE INDEX IF NOT EXISTS items_title ON items(kind, title);
            """)
        // Version 2: Jellyfin / Emby servers
        let version = try db.query("PRAGMA user_version") { $0.int(0) ?? 0 }.first ?? 0
        if version < 2 {
            try db.transaction {
                try db.exec("""
                    ALTER TABLE folders ADD COLUMN server TEXT;
                    ALTER TABLE items ADD COLUMN remote_id TEXT;
                    ALTER TABLE items ADD COLUMN episode_name TEXT;
                    ALTER TABLE items ADD COLUMN image TEXT;
                    ALTER TABLE items ADD COLUMN series_image TEXT;
                    ALTER TABLE items ADD COLUMN remote_file TEXT;
                    PRAGMA user_version = 2;
                    """)
            }
        }
        // Version 3: TMDB
        if version < 3 {
            try db.transaction {
                try db.exec("""
                    ALTER TABLE items ADD COLUMN tmdb_id INTEGER;
                    ALTER TABLE items ADD COLUMN overview TEXT;
                    ALTER TABLE items ADD COLUMN parsed_title TEXT;
                    ALTER TABLE items ADD COLUMN tmdb_checked REAL;
                    PRAGMA user_version = 3;
                    """)
            }
        }
        // Version 4: episode overviews, portrait posters
        if version < 4 {
            try db.transaction {
                try db.exec("""
                    ALTER TABLE items ADD COLUMN episode_overview TEXT;
                    ALTER TABLE items ADD COLUMN poster TEXT;
                    PRAGMA user_version = 4;
                    """)
            }
        }
        // Version 5: the language of the TMDB data is recorded (previously always zh-CN); refetched in it when the UI language changes
        if version < 5 {
            try db.transaction {
                try db.exec("""
                    ALTER TABLE items ADD COLUMN tmdb_lang TEXT;
                    UPDATE items SET tmdb_lang = 'zh-CN' WHERE tmdb_id IS NOT NULL;
                    PRAGMA user_version = 5;
                    """)
            }
        }
        // Version 6: Dolby Vision P5 files can have frame-grab covers now (DoviMapper); probe the ones without a cover again
        if version < 6 {
            try db.transaction {
                try db.exec("""
                    UPDATE items SET probed = 0 WHERE dv LIKE 'P5.%' AND thumb IS NULL AND remote_id IS NULL;
                    PRAGMA user_version = 6;
                    """)
            }
        }
        // Version 7: UHD Blu-ray Dolby Vision (enhancement layer in its own stream) is recognised now; probe again the
        // 4K HEVC HDR10 items that are not MKV / MP4 / MOV (disc folders, .iso, .m2ts / .ts)
        if version < 7 {
            try db.transaction {
                try db.exec("""
                    UPDATE items SET probed = 0
                     WHERE hdr = 'HDR10' AND codec = 'hevc' AND width >= 3840 AND remote_id IS NULL
                       AND lower(path) NOT LIKE '%.mkv' AND lower(path) NOT LIKE '%.mp4'
                       AND lower(path) NOT LIKE '%.mov' AND lower(path) NOT LIKE '%.m4v';
                    PRAGMA user_version = 7;
                    """)
            }
        }
    }

    private static func folder(_ r: SQLRow) -> LibraryFolder {
        LibraryFolder(id: r.int(0)!, path: r.text(1)!, remountURL: r.text(2), lastScan: r.double(3),
                      server: r.text(4).flatMap { try? JSONDecoder().decode(ServerAccount.self, from: Data($0.utf8)) })
    }
    private static let folderColumns = "id, path, remount_url, last_scan, server"

    @discardableResult private func sync<T>(_ body: () throws -> T) -> T? {
        queue.sync {
            do { return try body() } catch { print("[library] \(error)"); return nil }
        }
    }

    private func notify() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    // MARK: Folders

    func folders() -> [LibraryFolder] {
        let list: [LibraryFolder] = sync {
            try db.query("SELECT \(Self.folderColumns) FROM folders ORDER BY path", map: Self.folder)
        } ?? []
        // Libraries from before 0.1.5 kept server tokens in the database: move them to the keychain
        for f in list where f.server?.legacyToken == true { _ = addServer(f.server!) }
        return list
    }

    @discardableResult
    func addFolder(path: String, remountURL: String?) -> LibraryFolder? {
        let r: LibraryFolder? = sync {
            try db.run("INSERT OR IGNORE INTO folders(path, remount_url, added_at) VALUES(?, ?, ?)", path, remountURL, Date().timeIntervalSince1970)
            if let u = remountURL { try db.run("UPDATE folders SET remount_url = ? WHERE path = ?", u, path) }
            return try db.query("SELECT \(Self.folderColumns) FROM folders WHERE path = ?", path, map: Self.folder).first
        } ?? nil
        notify()
        return r
    }

    /// Adds a server account (logging in again as the same user on the same server updates the token)
    @discardableResult
    func addServer(_ a: ServerAccount) -> LibraryFolder? {
        let path = "server:\(a.serverID)/\(a.userID)"
        // The token goes to the keychain; if that fails, nothing is stored and the user is asked to log in again
        guard Keychain.set(a.token, for: a.keychainAccount) else { return nil }
        guard let json = try? String(data: JSONEncoder().encode(a), encoding: .utf8) else { return nil }
        let r: LibraryFolder? = sync {
            try db.run("INSERT OR IGNORE INTO folders(path, added_at) VALUES(?, ?)", path, Date().timeIntervalSince1970)
            try db.run("UPDATE folders SET server = ? WHERE path = ?", json, path)
            return try db.query("SELECT \(Self.folderColumns) FROM folders WHERE path = ?", path, map: Self.folder).first
        } ?? nil
        notify()
        return r
    }

    /// Server sync result: new items added, existing ones get updated details and watch state (the server's win), items gone from the server marked missing
    func applyRemote(folderID: Int, items: [RemoteItem]) -> ScanResult {
        var res = ScanResult()
        let old = stamps(folderID: folderID)
        sync {
            try db.transaction {
                var seen = Set<String>()
                for i in items {
                    let path = "server:\(folderID)/\(i.id)"
                    seen.insert(path)
                    if old[path] == nil {
                        try db.run("INSERT INTO items(folder_id, path, kind, title, added_at, probed, remote_id) VALUES(?, ?, ?, ?, ?, 1, ?)",
                                   folderID, path, i.kind.rawValue, i.title, i.addedAt, i.id)
                        res.added += 1
                    } else if old[path]!.missing { res.restored += 1 }
                    try db.run("""
                        UPDATE items SET kind = ?, title = ?, year = ?, season = ?, episode = ?, end_episode = ?, duration = ?,
                               width = ?, height = ?, codec = ?, hdr = ?, dv = ?, audio = ?, episode_name = ?, image = ?, series_image = ?,
                               remote_file = ?, added_at = ?, position = ?, watched = ?, played_at = ?, missing = 0,
                               overview = ?, episode_overview = ?, poster = ?
                        WHERE path = ?
                        """, i.kind.rawValue, i.title, i.year, i.season, i.episode, i.endEpisode, i.duration,
                        i.width, i.height, i.codec, i.hdr, i.dv, i.audio, i.episodeName, i.image, i.seriesImage,
                        i.fileName, i.addedAt, i.watched ? 0 : i.position, i.watched, i.playedAt,
                        i.kind == .movie ? i.overview : nil, i.kind == .episode ? i.overview : nil, i.poster, path)
                }
                for (path, o) in old where !seen.contains(path) && !o.missing {
                    try db.run("UPDATE items SET missing = 1 WHERE id = ?", o.id)
                    res.missing += 1
                }
            }
        }
        notify()
        return res
    }

    func removeFolder(_ id: Int) {
        let thumbs: [String] = sync {
            let t = try db.query("SELECT thumb FROM items WHERE folder_id = ? AND thumb IS NOT NULL", id) { $0.text(0)! }
            try db.run("DELETE FROM folders WHERE id = ?", id)
            return t
        } ?? []
        for t in thumbs { try? FileManager.default.removeItem(at: thumbsDirectory.appendingPathComponent(t)) }
        notify()
    }

    /// A network share was remounted at another mount point (e.g. /Volumes/Movies-1): folder and item paths change together
    func relocateFolder(_ id: Int, to newPath: String) {
        sync {
            guard let old = try db.query("SELECT path FROM folders WHERE id = ?", id, map: { $0.text(0)! }).first, old != newPath else { return }
            try db.transaction {
                try db.run("UPDATE folders SET path = ? WHERE id = ?", newPath, id)
                try db.run("UPDATE items SET path = ? || substr(path, ?) WHERE folder_id = ? AND substr(path, 1, ?) = ?",
                           newPath, old.count + 1, id, old.count, old)
            }
            print("[library] 文件夹位置变了: \(old) -> \(newPath)")
        }
        notify()
    }

    func setLastScan(_ folderID: Int) {
        sync { try db.run("UPDATE folders SET last_scan = ? WHERE id = ?", Date().timeIntervalSince1970, folderID) }
    }

    // MARK: For scanning

    struct FileStamp { let id: Int; let size: Int; let mtime: Double; let missing: Bool }

    func stamps(folderID: Int) -> [String: FileStamp] {
        let rows = sync {
            try db.query("SELECT path, id, size, mtime, missing FROM items WHERE folder_id = ?", folderID) {
                ($0.text(0)!, FileStamp(id: $0.int(1)!, size: $0.int(2)!, mtime: $0.double(3)!, missing: $0.int(4)! != 0))
            }
        } ?? []
        return Dictionary(rows, uniquingKeysWith: { a, _ in a })
    }

    struct ScanResult { var added = 0; var changed = 0; var missing = 0; var restored = 0 }

    /// One folder scanned: new files added, changed files parsed again and queued for probing, vanished ones marked missing (watch history kept)
    func applyScan(folderID: Int, files: [(path: String, size: Int, mtime: Double)]) -> ScanResult {
        var res = ScanResult()
        let now = Date().timeIntervalSince1970
        let old = stamps(folderID: folderID)
        sync {
            try db.transaction {
                var seen = Set<String>()
                for f in files {
                    seen.insert(f.path)
                    if let o = old[f.path] {
                        if o.size == f.size && abs(o.mtime - f.mtime) < 1 {
                            if o.missing { try db.run("UPDATE items SET missing = 0 WHERE id = ?", o.id); res.restored += 1 }
                            continue
                        }
                        try db.run("UPDATE items SET size = ?, mtime = ?, probed = 0, probe_error = NULL, missing = 0 WHERE id = ?", f.size, f.mtime, o.id)
                        res.changed += 1
                        continue
                    }
                    let p = NameParser.parse(path: f.path, folder: BluRay.isDiscRoot(f.path))
                    try db.run("""
                        INSERT INTO items(folder_id, path, size, mtime, kind, title, year, season, episode, end_episode, added_at)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """, folderID, f.path, f.size, f.mtime, p.kind.rawValue, p.title, p.year, p.season, p.episode, p.endEpisode, now)
                    res.added += 1
                }
                for (path, o) in old where !seen.contains(path) && !o.missing {
                    try db.run("UPDATE items SET missing = 1 WHERE id = ?", o.id)
                    res.missing += 1
                }
            }
        }
        if res.added + res.changed + res.missing + res.restored > 0 { notify() }
        return res
    }

    func unprobedItems(limit: Int = 50) -> [MediaItem] {
        sync { try db.query("SELECT \(Self.columns) FROM items WHERE probed = 0 AND missing = 0 ORDER BY added_at DESC, path LIMIT ?", limit, map: Self.item) } ?? []
    }

    /// probe_error of a disc image that holds no Blu-ray: kept (so it is not probed again) but never shown
    static let notVideo = "not-video"
    private static let shown = "missing = 0 AND (probe_error IS NULL OR probe_error != 'not-video')"

    struct ProbeInfo {
        var duration: Double?
        var width: Int?, height: Int?
        var codec: String?, hdr: String?, dv: String?, audio: String?
        var thumb: String?
        var error: String?
    }

    func saveProbe(_ id: Int, _ p: ProbeInfo) {
        let replaced: String? = sync {
            let old = try db.query("SELECT thumb FROM items WHERE id = ?", id) { $0.text(0) }.first ?? nil
            try db.run("""
                UPDATE items SET probed = 1, duration = ?, width = ?, height = ?, codec = ?, hdr = ?, dv = ?, audio = ?,
                       thumb = COALESCE(?, thumb), probe_error = ? WHERE id = ?
                """, p.duration, p.width, p.height, p.codec, p.hdr, p.dv, p.audio, p.thumb, p.error, id)
            // A probe run again makes a new cover file; the one it replaces is no longer used
            return p.thumb != nil && old != p.thumb ? old : nil
        } ?? nil
        if let replaced { try? FileManager.default.removeItem(at: thumbsDirectory.appendingPathComponent(replaced)) }
    }

    // MARK: Browsing

    private static let columns = """
        id, folder_id, path, size, kind, title, year, season, episode, end_episode, duration, width, height, codec, hdr, dv, audio,
        thumb, probed, probe_error, added_at, missing, position, watched, played_at,
        remote_id, episode_name, image, series_image, remote_file, tmdb_id, overview, parsed_title, episode_overview, poster
        """

    private static func item(_ r: SQLRow) -> MediaItem {
        MediaItem(id: r.int(0)!, folderID: r.int(1)!, path: r.text(2)!, size: r.int(3) ?? 0,
                  kind: ParsedName.Kind(rawValue: r.text(4)!) ?? .movie, title: r.text(5)!, year: r.int(6),
                  season: r.int(7), episode: r.int(8), endEpisode: r.int(9), duration: r.double(10),
                  width: r.int(11), height: r.int(12), codec: r.text(13), hdr: r.text(14), dvProfile: r.text(15),
                  audio: r.text(16), thumb: r.text(17), probed: r.int(18) != 0, probeError: r.text(19),
                  addedAt: r.double(20) ?? 0, missing: r.int(21) != 0, position: r.double(22) ?? 0,
                  watched: r.int(23) != 0, playedAt: r.double(24),
                  remoteID: r.text(25), episodeName: r.text(26), image: r.text(27), seriesImage: r.text(28), remoteFileName: r.text(29),
                  tmdbID: r.int(30), overview: r.text(31), parsedTitle: r.text(32),
                  episodeOverview: r.text(33), poster: r.text(34))
    }

    /// All items present (missing ones are not shown)
    func allItems() -> [MediaItem] {
        sync { try db.query("SELECT \(Self.columns) FROM items WHERE \(Self.shown)", map: Self.item) } ?? []
    }

    func item(path: String) -> MediaItem? {
        sync { try db.query("SELECT \(Self.columns) FROM items WHERE path = ?", path, map: Self.item).first } ?? nil
    }

    // MARK: TMDB

    /// Local items not yet matched (server items and manually edited ones are left alone)
    func unmatchedItems() -> [MediaItem] {
        sync { try db.query("SELECT \(Self.columns) FROM items WHERE remote_id IS NULL AND tmdb_checked IS NULL AND \(Self.shown) AND user_edited = 0"
                            // Disc images wait for the probe, which tells a film from an installer or data disc
                            + " AND (path NOT LIKE '%.iso' OR probed = 1)",
                            map: Self.item) } ?? []
    }

    /// Matched: the title becomes TMDB's (the old one stays in parsed_title); films get the backdrop, episodes the show's backdrop + each episode's title and still
    func saveMatch(_ ids: [Int], _ m: TMDB.Match, episodes: [Int: TMDB.EpisodeInfo]) {
        let now = Date().timeIntervalSince1970
        let lang = TMDB.language
        sync {
            try db.transaction {
                for id in ids {
                    guard let i = try db.query("SELECT \(Self.columns) FROM items WHERE id = ?", id, map: Self.item).first else { continue }
                    if i.kind == .episode {
                        let ep = i.season.flatMap { s in i.episode.flatMap { episodes[s * 10000 + $0] } }
                        try db.run("""
                            UPDATE items SET parsed_title = COALESCE(parsed_title, title), title = ?, year = COALESCE(?, year), tmdb_id = ?,
                                   overview = ?, series_image = ?, episode_name = COALESCE(?, episode_name), image = COALESCE(?, image),
                                   episode_overview = COALESCE(?, episode_overview), poster = ?, tmdb_checked = ?, tmdb_lang = ?
                            WHERE id = ?
                            """, m.title, m.year, m.id, m.overview, m.backdrop ?? m.poster, ep?.name.flatMap { $0.isEmpty ? nil : $0 }, ep?.still,
                            ep?.overview.flatMap { $0.isEmpty ? nil : $0 }, m.poster ?? "", now, lang, id)
                    } else {
                        try db.run("""
                            UPDATE items SET parsed_title = COALESCE(parsed_title, title), title = ?, year = COALESCE(?, year), tmdb_id = ?,
                                   overview = ?, image = ?, poster = ?, tmdb_checked = ?, tmdb_lang = ?
                            WHERE id = ?
                            """, m.title, m.year, m.id, m.overview, m.backdrop ?? m.poster, m.poster ?? "", now, lang, id)
                    }
                }
            }
        }
        notify()
    }

    /// Unmatched: the title goes back to the one parsed from the file name, TMDB images and details are cleared, and it is not matched automatically again
    func clearMatch(_ ids: [Int]) {
        let now = Date().timeIntervalSince1970
        sync {
            try db.transaction {
                for id in ids {
                    try db.run("""
                        UPDATE items SET title = COALESCE(parsed_title, title), parsed_title = NULL, tmdb_id = NULL, overview = NULL,
                               image = NULL, series_image = NULL, episode_name = NULL, episode_overview = NULL, poster = NULL, tmdb_lang = NULL,
                               tmdb_checked = ?
                        WHERE id = ? AND remote_id IS NULL
                        """, now, id)
                }
            }
        }
        notify()
    }

    /// Matched but needing details refetched: no poster yet (matched by an older version), or details not in `language`
    func itemsNeedingBackfill(language: String) -> [MediaItem] {
        sync { try db.query("""
            SELECT \(Self.columns) FROM items WHERE remote_id IS NULL AND tmdb_id IS NOT NULL AND missing = 0
                AND (poster IS NULL OR COALESCE(tmdb_lang, 'zh-CN') != ?)
            """, language, map: Self.item) } ?? []
    }

    /// Unmatched items queued again (new token, or TMDB was unreachable before)
    func resetUnmatched() {
        sync { try db.run("UPDATE items SET tmdb_checked = NULL WHERE tmdb_id IS NULL AND remote_id IS NULL") }
    }

    /// Searched but not found: no more automatic searches (manual rematch later)
    func markChecked(_ ids: [Int]) {
        let now = Date().timeIntervalSince1970
        sync { try db.transaction { for id in ids { try db.run("UPDATE items SET tmdb_checked = ? WHERE id = ?", now, id) } } }
    }

    // MARK: Watch history

    /// Called by the player on a timer: records the position; the last 30 seconds (or 95%) count as watched
    func recordProgress(path: String, position t: Double, duration: Double) {
        let now = Date().timeIntervalSince1970
        let done = duration > 0 && (t > duration - 30 || t / duration > 0.95)
        let n: Int = sync {
            if done {
                return try db.run("UPDATE items SET watched = 1, position = 0, played_at = ?, duration = COALESCE(duration, ?) WHERE path = ?", now, duration, path)
            } else if t >= 10 {
                return try db.run("UPDATE items SET position = ?, played_at = ?, duration = COALESCE(duration, ?) WHERE path = ?", t, now, duration, path)
            }
            return try db.run("UPDATE items SET played_at = ? WHERE path = ? AND played_at IS NULL", now, path)
        } ?? 0
        if n > 0 { notify() }
    }

    func setWatched(_ ids: [Int], _ watched: Bool) {
        sync {
            try db.transaction {
                for id in ids { try db.run("UPDATE items SET watched = ?, position = 0 WHERE id = ?", watched, id) }
            }
        }
        notify()
    }

    /// Manual edit of the parsed result (later rescans do not overwrite it)
    func setIdentity(_ id: Int, kind: ParsedName.Kind, title: String, year: Int?, season: Int?, episode: Int?) {
        sync {
            try db.run("UPDATE items SET kind = ?, title = ?, year = ?, season = ?, episode = ?, user_edited = 1 WHERE id = ?",
                       kind.rawValue, title, year, season, episode, id)
        }
        notify()
    }
}
