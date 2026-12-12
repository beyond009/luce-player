// 从旧名字 HDRPlayer 升级到 Luce: 搬过来片库目录和设置。只在第一次启动 Luce 时做一次。

import Foundation

enum Migration {
    private static let oldBundleID = "dev.local.HDRPlayer"
    private static let doneKey = "migratedFromHDRPlayer"

    static func run() {
        removeSavedPasswords()
        let d = UserDefaults.standard
        guard !d.bool(forKey: doneKey) else { return }
        defer { d.set(true, forKey: doneKey) }

        // 设置: 新的设置里没有的才搬 (不覆盖)
        if let old = d.persistentDomain(forName: oldBundleID) {
            for (k, v) in old where d.object(forKey: k) == nil && !k.hasPrefix("NS") { d.set(v, forKey: k) }
        }

        // 片库: Application Support/HDRPlayer → Application Support/Luce (新目录还不存在时)
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = base.appendingPathComponent("HDRPlayer", isDirectory: true)
        let new = base.appendingPathComponent("Luce", isDirectory: true)
        if fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: new.path) {
            try? fm.moveItem(at: old, to: new)
        }
    }

    /// Before 0.1.5 the address history and resume positions kept network addresses with their passwords. Strip them once.
    private static func removeSavedPasswords() {
        let d = UserDefaults.standard
        let doneKey = "removedSavedPasswords"
        guard !d.bool(forKey: doneKey) else { return }
        defer { d.set(true, forKey: doneKey) }
        if let list = d.stringArray(forKey: "urlHistory") {
            var seen = Set<String>()
            d.set(list.map(NetSource.withoutPassword).filter { seen.insert($0).inserted }, forKey: "urlHistory")
        }
        if let pos = d.dictionary(forKey: "resumePositions") {
            var out: [String: Any] = [:]
            for (k, v) in pos { out[k.hasPrefix("/") ? k : NetSource.withoutPassword(k)] = v }
            d.set(out, forKey: "resumePositions")
        }
    }
}
