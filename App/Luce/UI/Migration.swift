// Upgrading from the old name HDRPlayer to Luce: moves the library folder and settings. Done once, on Luce's first launch.

import Foundation

enum Migration {
    private static let oldBundleID = "dev.local.HDRPlayer"
    private static let doneKey = "migratedFromHDRPlayer"

    static func run() {
        removeSavedPasswords()
        let d = UserDefaults.standard
        guard !d.bool(forKey: doneKey) else { return }
        defer { d.set(true, forKey: doneKey) }

        // Settings: only those missing from the new settings are moved (nothing overwritten)
        if let old = d.persistentDomain(forName: oldBundleID) {
            for (k, v) in old where d.object(forKey: k) == nil && !k.hasPrefix("NS") { d.set(v, forKey: k) }
        }

        // Library: Application Support/HDRPlayer → Application Support/Luce (when the new folder does not exist yet)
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
