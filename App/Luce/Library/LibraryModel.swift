// Library UI data: read from LibraryStore and arranged as Continue Watching / Recently Added / Movies / TV Shows.

import AppKit
import Combine
import SwiftUI

struct Show: Identifiable, Equatable {
    let id: String                 // Show name, lower case
    var title: String
    var year: Int?
    var episodes: [MediaItem]      // Sorted by season, episode
    var seasons: [Int] { Array(Set(episodes.compactMap(\.season))).sorted() }
    var unwatched: Int { episodes.filter { !$0.watched }.count }
    var cover: MediaItem? { episodes.first { $0.seriesImage != nil } ?? episodes.first { $0.thumb != nil || $0.image != nil } }
    var addedAt: Double { episodes.map(\.addedAt).max() ?? 0 }
    var badgeSource: MediaItem? { episodes.first { $0.probed } }
    /// Up next: the most recently watched episode if unfinished, otherwise the first unwatched episode after it
    var nextUp: MediaItem? {
        if let last = episodes.filter({ $0.playedAt != nil }).max(by: { ($0.playedAt ?? 0) < ($1.playedAt ?? 0) }) {
            if !last.watched { return last }
            if let i = episodes.firstIndex(of: last) { return episodes[(i + 1)...].first { !$0.watched } }
        }
        return nil
    }
}

// MARK: Filtering and sorting (films, shows, server pages)

enum LibrarySort: String, CaseIterable, Identifiable {
    case added, title, year, played
    var id: String { rawValue }
    var label: String { ["added": String(localized: "最近添加"), "title": String(localized: "片名"), "year": String(localized: "年份"), "played": String(localized: "最近观看")][rawValue]! }
}

enum WatchFilter: String, CaseIterable, Identifiable {
    case all, unwatched, inProgress, watched
    var id: String { rawValue }
    var label: String { ["all": String(localized: "全部"), "unwatched": String(localized: "未看"), "inProgress": String(localized: "看了一半"), "watched": String(localized: "已看")][rawValue]! }
}

enum HDRFilter: String, CaseIterable, Identifiable {
    case all, dv, hdr10, hlg, anyHDR, sdr
    var id: String { rawValue }
    var label: String { ["all": String(localized: "全部"), "dv": String(localized: "杜比视界"), "hdr10": "HDR10", "hlg": "HLG", "anyHDR": String(localized: "任意 HDR"), "sdr": "SDR"][rawValue]! }
    func matches(_ hdr: String?) -> Bool {
        switch self {
        case .all: return true
        case .dv: return hdr == "DV"
        case .hdr10: return hdr == "HDR10"
        case .hlg: return hdr == "HLG"
        case .anyHDR: return hdr == "DV" || hdr == "HDR10" || hdr == "HLG"
        case .sdr: return hdr == "SDR"
        }
    }
}

enum ResolutionFilter: String, CaseIterable, Identifiable {
    case all, uhd, fhd, lower
    var id: String { rawValue }
    var label: String { ["all": String(localized: "全部"), "uhd": "4K", "fhd": "1080p", "lower": String(localized: "更低")][rawValue]! }
    func matches(_ r: String?) -> Bool {
        switch self {
        case .all: return true
        case .uhd: return r == "4K"
        case .fhd: return r == "1080p"
        case .lower: return r == "720p" || r == "SD"
        }
    }
}

/// Film detail page (by item ID)
struct MovieRoute: Hashable { let id: Int }

/// What to rematch: one film, or all episodes of one show
struct RematchTarget: Identifiable {
    let id = UUID()
    var items: [MediaItem]
    var isShow: Bool { items.first?.kind == .episode }
    var query: String { items.first?.searchTitle ?? "" }
    var year: Int? { items.first.flatMap { $0.tmdbID == nil ? $0.year : nil } }   // A matched year comes from TMDB and may be wrong
}

enum LibrarySection: Hashable {
    case home, movies, shows, all
    case folder(Int)
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var folders: [LibraryFolder] = []
    @Published private(set) var status: String?
    @Published private(set) var serverErrors: [Int: String] = [:]
    @Published var showingLogin = false
    @Published var showingShares = false
    @Published var navPath = NavigationPath()
    // Filtering and sorting (kept in preferences)
    @Published var sort = LibrarySort(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .added {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "librarySort") }
    }
    @Published var watchFilter = WatchFilter(rawValue: UserDefaults.standard.string(forKey: "libraryWatchFilter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(watchFilter.rawValue, forKey: "libraryWatchFilter") }
    }
    @Published var hdrFilter = HDRFilter(rawValue: UserDefaults.standard.string(forKey: "libraryHDRFilter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(hdrFilter.rawValue, forKey: "libraryHDRFilter") }
    }
    @Published var resolutionFilter = ResolutionFilter(rawValue: UserDefaults.standard.string(forKey: "libraryResFilter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(resolutionFilter.rawValue, forKey: "libraryResFilter") }
    }
    var filtersActive: Bool { watchFilter != .all || hdrFilter != .all || resolutionFilter != .all }
    func clearFilters() { watchFilter = .all; hdrFilter = .all; resolutionFilter = .all }
    @Published var rematchTarget: RematchTarget?
    @Published var search = ""
    @Published var section: LibrarySection? = .home

    let store: LibraryStore
    let scanner: LibraryScanner
    /// Play: (file, where to start; nil = resume)
    var onPlay: ((URL, Double?) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var reloadPending = false

    init(store: LibraryStore = .shared, scanner: LibraryScanner = .shared) {
        self.store = store
        self.scanner = scanner
        reload()
        observers.append(NotificationCenter.default.addObserver(forName: LibraryStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReload() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: LibraryScanner.statusChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.status = self.scanner.status
                if self.status == nil { self.serverErrors = self.scanner.serverErrors }
            }
        })
    }

    /// Data changes often during a scan; refreshes are merged to at most one every 0.5 seconds
    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.reloadPending = false
            self.reload()
        }
    }

    func reload() {
        items = store.allItems()
        folders = store.folders()
    }

    var localFolders: [LibraryFolder] { folders.filter { !$0.isServer } }
    var servers: [LibraryFolder] { folders.filter(\.isServer) }
    func account(_ folderID: Int) -> ServerAccount? { folders.first { $0.id == folderID }?.server }

    /// Cover: a thumbnail file for local items; for server items the server's image (episode cards use the show's)
    func cover(_ item: MediaItem?, series: Bool = false) -> (file: String?, remote: URL?) {
        guard let item else { return (nil, nil) }
        if item.isRemote, let a = account(item.folderID), let p = series ? (item.seriesImage ?? item.image) : item.image {
            return (nil, MediaServer.imageURL(a, path: p))
        }
        // Local videos matched on TMDB use the TMDB image (full URL), otherwise the thumbnail
        if let p = series ? (item.seriesImage ?? item.image) : item.image, p.hasPrefix("http"), let u = URL(string: p) { return (item.thumb, u) }
        return (item.thumb, nil)
    }

    /// Portrait poster; falls back to the thumbnail (cropped to portrait) when there is none
    func posterSource(_ item: MediaItem?) -> (file: String?, remote: URL?) {
        guard let item else { return (nil, nil) }
        if let p = item.poster {
            if p.hasPrefix("http") { return (item.thumb, URL(string: p)) }
            if item.isRemote, let a = account(item.folderID) { return (nil, MediaServer.imageURL(a, path: p, maxWidth: 400)) }
        }
        return cover(item, series: true)
    }

    // MARK: Arranging

    private func matches(_ s: String) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || s.localizedCaseInsensitiveContains(q)
    }

    var movies: [MediaItem] { movies(in: nil) }
    var shows: [Show] { shows(in: nil) }

    /// folder = nil: everything; otherwise only this folder's / server's
    func movies(in folder: Int?) -> [MediaItem] {
        items.filter { $0.kind == .movie && (folder == nil || $0.folderID == folder) && (matches($0.title) || matches($0.fileName)) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func shows(in folder: Int?) -> [Show] {
        let eps = items.filter { $0.kind == .episode && (folder == nil || $0.folderID == folder) }
        var groups: [String: [MediaItem]] = [:]
        for e in eps { groups[e.showKey, default: []].append(e) }
        return groups.map { key, list in
            let sorted = list.sorted { ($0.season ?? 0, $0.episode ?? 0, $0.path) < ($1.season ?? 0, $1.episode ?? 0, $1.path) }
            return Show(id: key, title: sorted[0].title, year: list.compactMap(\.year).min(), episodes: sorted)
        }
        .filter { matches($0.title) }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func show(_ id: String) -> Show? { shows.first { $0.id == id } }

    /// Continue Watching: half-watched films + the next episode of each show, most recently watched first
    var continueWatching: [MediaItem] { continueWatching(in: nil) }

    func continueWatching(in folder: Int?) -> [MediaItem] {
        let movies = items.filter { $0.kind == .movie && $0.position > 0 && !$0.watched && (folder == nil || $0.folderID == folder) }
        let eps = shows(in: folder).compactMap(\.nextUp)
        return (movies + eps).sorted { latestPlay($0) > latestPlay($1) }.prefix(20).map { $0 }
    }

    private func latestPlay(_ i: MediaItem) -> Double {
        if i.kind == .episode, let s = show(i.showKey) { return s.episodes.compactMap(\.playedAt).max() ?? 0 }
        return i.playedAt ?? 0
    }

    /// Recently Added: films, and shows (by when their newest episode was added)
    var recentlyAdded: [LibraryEntry] {
        let m = items.filter { $0.kind == .movie }.map { LibraryEntry.movie($0) }
        let s = shows.map { LibraryEntry.show($0) }
        return (m + s).sorted { $0.addedAt > $1.addedAt }.prefix(24).map { $0 }
    }

    func items(inFolder id: Int) -> [MediaItem] {
        items.filter { $0.folderID == id && (matches($0.title) || matches($0.fileName)) }.sorted(by: Self.listOrder)
    }

    var allSorted: [MediaItem] {
        items.filter { matches($0.title) || matches($0.fileName) }.sorted(by: Self.listOrder)
    }

    /// Local items by path; server items have no path, so by title, season, episode
    private static func listOrder(_ a: MediaItem, _ b: MediaItem) -> Bool {
        if a.isRemote != b.isRemote { return !a.isRemote }
        if !a.isRemote { return a.path.localizedStandardCompare(b.path) == .orderedAscending }
        if a.title != b.title { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
        return (a.season ?? 0, a.episode ?? 0) < (b.season ?? 0, b.episode ?? 0)
    }

    // MARK: Filtered films and shows

    func filteredMovies(in folder: Int?) -> [MediaItem] {
        let list = movies(in: folder).filter { m in
            hdrFilter.matches(m.hdr) && resolutionFilter.matches(m.resolutionLabel) && {
                switch watchFilter {
                case .all: return true
                case .unwatched: return !m.watched && m.position == 0
                case .inProgress: return !m.watched && m.position > 0
                case .watched: return m.watched
                }
            }()
        }
        switch sort {
        case .title: return list   // movies(in:) is already sorted by title
        case .added: return list.sorted { $0.addedAt > $1.addedAt }
        case .year: return list.sorted { ($0.year ?? 0, $1.title) > ($1.year ?? 0, $0.title) }
        case .played: return list.sorted { ($0.playedAt ?? 0) > ($1.playedAt ?? 0) }
        }
    }

    func filteredShows(in folder: Int?) -> [Show] {
        let list = shows(in: folder).filter { s in
            s.episodes.contains { hdrFilter.matches($0.hdr) && resolutionFilter.matches($0.resolutionLabel) } && {
                switch watchFilter {
                case .all: return true
                case .unwatched: return !s.episodes.contains { $0.watched || $0.position > 0 }
                case .inProgress: return s.unwatched > 0 && s.episodes.contains { $0.watched || $0.position > 0 }
                case .watched: return s.unwatched == 0
                }
            }()
        }
        switch sort {
        case .title: return list
        case .added: return list.sorted { $0.addedAt > $1.addedAt }
        case .year: return list.sorted { ($0.year ?? 0, $1.title) > ($1.year ?? 0, $0.title) }
        case .played: return list.sorted { ($0.episodes.compactMap(\.playedAt).max() ?? 0) > ($1.episodes.compactMap(\.playedAt).max() ?? 0) }
        }
    }

    // MARK: Actions

    func item(_ id: Int) -> MediaItem? { items.first { $0.id == id } }

    /// Display title for prev/next tooltips and toasts
    private static func navTitle(for item: MediaItem) -> String {
        if item.kind == .episode {
            return [item.title, item.episodeLabel, item.episodeName]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }
        return item.title
    }

    /// Read-only lookup of previous / next episodes for the current URL (never registers or mutates RemotePlayback).
    func episodeNavigation(for url: URL) -> PlaylistNavigation.LibraryState {
        let path = url.isFileURL ? url.path : RemotePlayback.shared.libraryPath(for: url)
        guard let path else { return .notLibraryEpisode }
        let cur = items.first(where: { $0.path == path }) ?? {
            guard url.isFileURL else { return nil }
            let resolved = url.resolvingSymlinksInPath().path
            return items.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == resolved }
        }()
        guard let cur, cur.kind == .episode,
              let eps = show(cur.showKey)?.episodes,
              let i = eps.firstIndex(where: { $0.id == cur.id }) else { return .notLibraryEpisode }
        let prev = i > 0 ? (eps[i - 1].id, Self.navTitle(for: eps[i - 1])) : nil
        let next = i + 1 < eps.count ? (eps[i + 1].id, Self.navTitle(for: eps[i + 1])) : nil
        return .episode(previous: prev, next: next)
    }

    /// Resolves a library item ID when actually navigating to play it (registers RemotePlayback for server items).
    func openTarget(forItemID id: Int) -> (url: URL, startAt: Double?, title: String)? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        if item.isRemote {
            guard let url = playURL(item) else { return nil }
            // Read fresh progress directly from SQLite to avoid the 0.5s debounce on `items` during rapid switching.
            let fresh = store.item(path: item.path) ?? item
            let start: Double = (Prefs.resumePlayback && fresh.position > 0 && !fresh.watched) ? fresh.position : 0
            return (url, start, Self.navTitle(for: item))
        }
        return (item.url, nil, Self.navTitle(for: item))
    }

    /// Scope key for persisting subtitle choices: shared across all episodes of a show, per item for remote movies.
    func subtitleScope(for url: URL) -> String? {
        let path = url.isFileURL ? url.path : RemotePlayback.shared.libraryPath(for: url)
        guard let path else { return nil }
        let cur = items.first(where: { $0.path == path }) ?? {
            guard url.isFileURL else { return nil }
            let real = url.resolvingSymlinksInPath().path
            return items.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == real }
        }()
        guard let cur else { return nil }
        if cur.kind == .episode { return "show:\(cur.showKey)" }
        if cur.isRemote { return "remote:\(cur.path)" }
        return nil
    }

    /// Read-only TMDB metadata for a local library file (used for TheIntroDB fallback).
    func tmdbMetadata(for url: URL) -> (tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool)? {
        guard url.isFileURL else { return nil }
        let direct = store.item(path: url.path)
        let resolved = direct ?? {
            let real = url.resolvingSymlinksInPath().path
            return items.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == real }
        }()
        guard let item = resolved, let tmdbID = item.tmdbID else { return nil }
        return (tmdbID: tmdbID, season: item.season, episode: item.episode, isMovie: item.kind == .movie)
    }

    func tmdbMetadata(forItemID id: Int) -> (tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool)? {
        guard let item = items.first(where: { $0.id == id }), !item.isRemote, let tmdbID = item.tmdbID else { return nil }
        return (tmdbID: tmdbID, season: item.season, episode: item.episode, isMovie: item.kind == .movie)
    }

    /// Local episode URLs after `id` in the same show (used by auto-advance to skip unplayable files).
    func upcomingEpisodeURLs(afterItemID id: Int, limit: Int = 5) -> [URL] {
        guard let cur = items.first(where: { $0.id == id }), cur.kind == .episode,
              let eps = show(cur.showKey)?.episodes,
              let i = eps.firstIndex(where: { $0.id == cur.id }) else { return [] }
        return eps.dropFirst(i + 1).filter { !$0.isRemote }.prefix(limit).map(\.url)
    }

    /// Playback URL of a server item (registered with RemotePlayback so progress is reported to the server)
    private func playURL(_ item: MediaItem) -> URL? {
        let source = versionChoice[item.id]
        guard let rid = item.remoteID, let a = account(item.folderID),
              let url = MediaServer.streamURL(a, itemID: rid, sourceID: source) else { return nil }
        let title = item.kind == .episode ? "\(item.title) \(item.episodeLabel ?? "")" + (item.episodeName.map { " \($0)" } ?? "") : item.title
        RemotePlayback.shared.register(url: url, account: a, itemID: rid, path: item.path, title: title, sourceID: source)
        return url
    }

    /// Version chosen for a multi-version server item (item ID → media source ID), for this session
    @Published var versionChoice: [Int: String] = [:]

    /// A server item's versions; empty for local files or when the server cannot be reached
    func versions(of item: MediaItem) async -> [MediaServer.MediaVersion] {
        guard let rid = item.remoteID, let a = account(item.folderID) else { return [] }
        return (try? await MediaServer.versions(a, itemID: rid)) ?? []
    }

    /// Click: films open their detail page, episodes open their show's page
    func open(_ item: MediaItem) {
        if item.kind == .episode { navPath.append(item.showKey) } else { navPath.append(MovieRoute(id: item.id)) }
    }

    /// The show's ID changed after a rematch: replace the show page being viewed with the new one
    func replaceCurrentShow(with id: String) {
        guard !navPath.isEmpty else { return }
        navPath.removeLast()
        navPath.append(id)
    }

    /// Rematches to the TMDB entry the user picked. Shows: the whole show together, with each episode's title and still. Returns the new show ID (the show page must move to it)
    @discardableResult
    func rematch(_ target: RematchTarget, to picked: TMDB.Match) async -> String? {
        let m = await TMDB.completed(picked, tv: target.isShow) ?? picked
        let ids = target.items.map(\.id)
        store.clearMatch(ids)
        let eps = target.isShow ? await TMDB.episodes(tv: m.id, seasons: Set(target.items.compactMap(\.season))) : [:]
        store.saveMatch(ids, m, episodes: eps)
        reload()
        return target.isShow ? "tmdb\(m.id)" : nil
    }

    /// Unmatch: back to the title from the file name; returns the new show ID
    @discardableResult
    func unmatch(_ target: RematchTarget) -> String? {
        store.clearMatch(target.items.map(\.id))
        reload()
        return target.isShow ? item(target.items[0].id)?.showKey : nil
    }

    func play(_ item: MediaItem, fromStart: Bool = false) {
        if item.isRemote {
            guard let url = playURL(item) else { return }
            onPlay?(url, fromStart ? 0 : item.position)
            return
        }
        onPlay?(item.url, fromStart ? 0 : nil)
    }

    func setWatched(_ items: [MediaItem], _ watched: Bool) {
        store.setWatched(items.map(\.id), watched)
        for i in items {
            if let rid = i.remoteID, let a = account(i.folderID) {
                Task { await MediaServer.setPlayed(a, itemID: rid, watched) }
            } else if watched {
                ResumeStore.clear(for: i.url)
            }
        }
    }

    /// Logs in to a server and adds it to the library; throws on error, for the login sheet to show
    func addServer(address: String, user: String, password: String) async throws {
        let a = try await MediaServer.connect(address: address, user: user, password: password)
        guard let f = store.addServer(a) else { return }
        reload()
        section = .folder(f.id)
        scanner.scan(folders: [f])
    }

    func revealInFinder(_ item: MediaItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    /// Connects to an SMB server or share (system login and share dialogs); gives the local folder to start from
    func connectShare(_ url: URL, completion: @escaping (Result<URL, NetSource.MountError>) -> Void) {
        NetSource.connect(url, completion: completion)
    }

    func addFolder(startingAt dir: URL? = nil) {
        let p = NSOpenPanel()
        if let dir { p.directoryURL = dir }
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = String(localized: "添加到片库")
        p.message = String(localized: "选择放电影或剧集的文件夹 (可以是 NAS 上已连接的共享文件夹)")
        guard p.runModal() == .OK else { return }
        for u in p.urls { scanner.addFolder(u) }
        reload()
    }

    func removeFolder(_ f: LibraryFolder) {
        let a = NSAlert()
        a.messageText = String(localized: "从片库移除“\(f.name)”？")
        a.informativeText = f.isServer ? String(localized: "会退出这个服务器的登录。服务器上的内容和观看记录不受影响。")
                                       : String(localized: "只是不再显示, 不会删除任何文件。这个文件夹的观看记录会一起清除。")
        a.addButton(withTitle: String(localized: "移除"))
        a.addButton(withTitle: String(localized: "取消"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if let s = f.server { MediaServer.logout(s) }
        store.removeFolder(f.id)
        if section == .folder(f.id) { section = .home }
        reload()
    }

    func rescan() { scanner.scanAll() }
    func rescan(_ f: LibraryFolder) { scanner.scan(folders: [f]) }
}

/// One grid entry: a film or a show
enum LibraryEntry: Identifiable {
    case movie(MediaItem)
    case show(Show)
    var id: String {
        switch self {
        case .movie(let m): return "m\(m.id)"
        case .show(let s): return "s\(s.id)"
        }
    }
    var addedAt: Double {
        switch self {
        case .movie(let m): return m.addedAt
        case .show(let s): return s.addedAt
        }
    }
}
