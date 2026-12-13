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
