// 记住每个文件的播放进度 (UserDefaults, 按文件路径 + 大小区分; 网络地址按完整地址)

import Foundation

enum ResumeStore {
    private static let key = "resumePositions"
    private static let maxEntries = 200

    private static func id(_ url: URL) -> String {
        guard url.isFileURL else { return NetSource.withoutPassword(url.absoluteString) }   // 网络地址: 按地址区分 (不含密码)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(url.path)|\(size)"
    }

    static func position(for url: URL) -> Double? {
        if RemotePlayback.shared.isRemote(url) { return nil }   // 片库已经给了开始位置
        let d = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]
        return d?[id(url)]?["t"]
    }

    /// 播放进度和总时长 (启动页"最近播放"用; 旧记录没有时长, duration 为 0)
    static func progress(for url: URL) -> (position: Double, duration: Double)? {
        let d = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]
        guard let e = d?[id(url)], let t = e["t"] else { return nil }
        return (t, e["d"] ?? 0)
    }

    static func clear(for url: URL) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        d.removeValue(forKey: id(url))
        UserDefaults.standard.set(d, forKey: key)
    }

    /// 播到快结束 (最后 30 秒) 或刚开始 (前 10 秒) 时不记录。片库里的文件同时更新片库的观看记录
    static func save(_ t: Double, duration: Double, for url: URL) {
        if isScriptedRun { return }
        if url.isFileURL { LibraryStore.shared.recordProgress(path: url.path, position: t, duration: duration) }
        else if RemotePlayback.shared.save(url: url, position: t, duration: duration) { return }   // Jellyfin / Emby: 记在片库和服务器上
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        let k = id(url)
        if t < 10 || (duration > 0 && t > duration - 30) {
            d.removeValue(forKey: k)
        } else {
            d[k] = ["t": t, "d": duration, "at": Date().timeIntervalSince1970]
        }
        if d.count > maxEntries {   // 只保留最近的
            let old = d.sorted { ($0.value["at"] ?? 0) < ($1.value["at"] ?? 0) }.prefix(d.count - maxEntries)
            for (k, _) in old { d.removeValue(forKey: k) }
        }
        UserDefaults.standard.set(d, forKey: key)
    }

    /// Drop saved positions whose key (path or address) contains the text (used by --forget-recents)
    static func forget(matching text: String) {
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        for k in d.keys where k.contains(text) { d.removeValue(forKey: k) }
        UserDefaults.standard.set(d, forKey: key)
    }

    /// Local files with a saved position that still exist, oldest first (used by --forget-recents to rebuild Recent)
    static func savedFiles() -> [URL] {
        let d = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        return d.compactMap { k, v -> (URL, Double)? in
            guard k.hasPrefix("/"), let bar = k.lastIndex(of: "|") else { return nil }
            let path = String(k[..<bar])
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return (URL(fileURLWithPath: path), v["at"] ?? 0)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}
