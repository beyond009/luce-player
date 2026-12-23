// Which files the player treats as video or audio, and the folder playlist (previous / next, auto-advance).

import Foundation

enum MediaFiles {
    static let video: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "avi", "ts", "m2ts", "mts",
                                     "wmv", "flv", "mpg", "mpeg", "vob", "ogv", "3gp", "mk3d",
                                     "rmvb", "rm", "asf", "divx", "f4v", "mxf", "m2v", "dv", "iso"]
    static let audio: Set<String> = ["mp3", "flac", "m4a", "aac", "wav", "aiff", "aif", "ogg", "oga", "opus",
                                     "wma", "ape", "wv", "alac", "ac3", "eac3", "dts", "mka", "dsf", "dff", "tta"]

    /// The files of the same kind in the file's folder, in Finder order (1, 2, 10). For audio the folder's audio
    /// (an album), otherwise its videos
    static func folderPlaylist(for url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                   options: [.skipsHiddenFiles])) ?? []
        let kinds = audio.contains(url.pathExtension.lowercased()) ? audio : video
        // Rebuilt on the folder as given: the listing comes back with symlinks resolved (/var → /private/var, a linked
        // media folder), and the current file must still be found in it by path
        return files.filter { kinds.contains($0.pathExtension.lowercased()) }
            .map { dir.appendingPathComponent($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

/// Result of resolving previous / next items for the currently playing (or opening) URL.
struct TrackNav: Equatable {
    enum Target: Equatable {
        case file(URL)
        case library(id: Int, title: String)
    }
    var previous: Target?
    var next: Target?
    var isEpisode: Bool = false

    var hasPrevious: Bool { previous != nil }
    var hasNext: Bool { next != nil }
    var showButtons: Bool { hasPrevious || hasNext }

    var previousTitle: String? {
        switch previous {
        case .file(let u): return u.deletingPathExtension().lastPathComponent
        case .library(_, let t): return t
        case nil: return nil
        }
    }
    var nextTitle: String? {
        switch next {
        case .file(let u): return u.deletingPathExtension().lastPathComponent
        case .library(_, let t): return t
        case nil: return nil
        }
    }
}

/// Pure resolution rules for previous/next navigation (read-only; no side effects).
enum PlaylistNavigation {
    /// Library lookup result for the current URL.
    enum LibraryState: Equatable {
        /// Not an episode in the library (movie, external file, plain stream) -> use folderPlaylist when applicable.
        case notLibraryEpisode
        /// Known episode in the library: strictly follow show episode order (never jump to unrelated files in a mixed folder).
        case episode(previous: (id: Int, title: String)?, next: (id: Int, title: String)?)

        static func == (lhs: LibraryState, rhs: LibraryState) -> Bool {
            switch (lhs, rhs) {
            case (.notLibraryEpisode, .notLibraryEpisode): return true
            case (.episode(let lp, let ln), .episode(let rp, let rn)):
                return lp?.id == rp?.id && lp?.title == rp?.title && ln?.id == rn?.id && ln?.title == rn?.title
            default: return false
            }
        }
    }

    static func resolve(currentURL: URL?, isDisc: Bool, folderPlaylist: [URL], library: LibraryState) -> TrackNav {
        guard let currentURL else { return TrackNav() }
        switch library {
        case .episode(let prev, let next):
            return TrackNav(
                previous: prev.map { .library(id: $0.id, title: $0.title) },
                next: next.map { .library(id: $0.id, title: $0.title) },
                isEpisode: true
            )
        case .notLibraryEpisode:
            guard !isDisc, currentURL.isFileURL else { return TrackNav() }
            let idx = folderPlaylist.firstIndex { $0.path == currentURL.path }
                ?? folderPlaylist.firstIndex { $0.resolvingSymlinksInPath().path == currentURL.resolvingSymlinksInPath().path }
            guard let idx else { return TrackNav() }
            let prev = idx > 0 ? TrackNav.Target.file(folderPlaylist[idx - 1]) : nil
            let next = idx + 1 < folderPlaylist.count ? TrackNav.Target.file(folderPlaylist[idx + 1]) : nil
            return TrackNav(previous: prev, next: next, isEpisode: false)
        }
    }
}
