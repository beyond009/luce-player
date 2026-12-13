// Blu-ray disc images (.iso): mounted read-only with hdiutil(1), the documented disk-image tool that ships with macOS,
// then played as a BDMV folder (BluRay.swift). Mounts are hidden from Finder (-nobrowse) and live under a folder per
// Luce process, so ones left behind by a crash can be found and detached at the next launch without touching another
// running Luce. An image the user already mounted (in Finder) is used where it is and left mounted.
// Each Demuxer holds the image while it is open; the image is detached a few seconds after the last one lets go,
// so reopening (software fallback, the scrub preview, the next probe) does not mount it again.

import Foundation

enum DiscImage {
    static let extensions: Set<String> = ["iso"]

    static func isImage(_ url: URL) -> Bool {
        url.isFileURL && extensions.contains(url.pathExtension.lowercased())
    }

    enum Failure: Error, CustomStringConvertible {
        case mount(String)          // hdiutil could not attach it
        case dvd                    // a DVD image (VIDEO_TS): not supported
        case notVideo               // mounted, but no BDMV folder (a software or data disc)
        case cancelled
        var description: String {
            switch self {
            case .mount(let s): return String(localized: "无法打开这个光盘镜像") + (s.isEmpty ? "" : "\n" + s)
            case .dvd: return String(localized: "DVD 镜像暂不支持, 目前只支持蓝光镜像")
            case .notVideo: return String(localized: "这个镜像里没有蓝光视频 (BDMV)")
            case .cancelled: return String(localized: "已取消")
            }
        }
    }

    /// Where images are mounted: a folder per process inside the per-user temporary folder, so one Luce never
    /// detaches what another running Luce has mounted
    static let mountBase = FileManager.default.temporaryDirectory.appendingPathComponent("LuceDiscImages", isDirectory: true)
    static let mountRoot: URL = {
        let u = mountBase.appendingPathComponent("\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// owned: mounted by us under mountRoot. An image the user had already mounted (in Finder) is borrowed: hdiutil
    /// hands back its existing mount, which is used but never detached by Luce
    private struct Mount { var point: URL; var users: Int; var generation: Int; var owned: Bool }
    private static let lock = NSLock()          // guards mounts
    /// Held around every hdiutil attach and detach: one image is never mounted twice, and a delayed detach cannot
    /// unmount an image that a new open has just picked up
    private static let attachLock = NSLock()
    private static var mounts: [String: Mount] = [:]
    private static var generation = 0
    static var detachDelay: Double = 8

    /// Mounts the image (or reuses its mount) and returns the disc folder, the one holding BDMV.
    /// Blocks while hdiutil runs (about a second, longer on a network share): call off the main thread.
    /// Every successful call needs a matching release(_:).
    static func acquire(_ url: URL, cancelled: () -> Bool = { false }) throws -> URL {
        let key = url.standardizedFileURL.path
        attachLock.lock(); defer { attachLock.unlock() }
        lock.lock()
        if var m = mounts[key], FileManager.default.fileExists(atPath: m.point.path) {
            m.users += 1; mounts[key] = m
            lock.unlock()
            return try checked(m.point, key)
        }
        // An entry whose volume is gone (ejected outside Luce): its holders will still release, so their count is kept
        let earlier = mounts[key]?.users ?? 0
        lock.unlock()
        if cancelled() { throw Failure.cancelled }
        let point = try attach(key, cancelled: cancelled)
        let owned = isUnder(point, mountRoot)
        lock.lock()
        generation += 1
        mounts[key] = Mount(point: point, users: earlier + 1, generation: generation, owned: owned)
        lock.unlock()
        return try checked(point, key)
    }

    /// The mounted image must hold a Blu-ray; otherwise the hold is given back before throwing
    private static func checked(_ point: URL, _ key: String) throws -> URL {
        if BluRay.isDiscRoot(point.path) { return point }
        release(URL(fileURLWithPath: key))
        let fm = FileManager.default
        if fm.fileExists(atPath: point.appendingPathComponent("VIDEO_TS").path) { throw Failure.dvd }
        throw Failure.notVideo
    }

    static func release(_ url: URL) {
        let key = url.standardizedFileURL.path
        lock.lock()
        guard var m = mounts[key] else { lock.unlock(); return }
        m.users -= 1
        mounts[key] = m
        let gen = m.generation
        lock.unlock()
        guard m.users <= 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + detachDelay) {
            attachLock.lock(); defer { attachLock.unlock() }
            lock.lock()
            // Still unused, and not unmounted and mounted again meanwhile
            guard let m = mounts[key], m.users <= 0, m.generation == gen else { lock.unlock(); return }
            mounts[key] = nil
            lock.unlock()
            if m.owned { detach(m.point, force: false) }
        }
    }

    /// At quit: everything we mounted (not images the user had mounted)
    static func detachAll() {
        lock.lock()
        let points = mounts.values.filter(\.owned).map(\.point)
        mounts.removeAll()
        lock.unlock()
        for p in points { detach(p, force: true) }
    }

    /// At launch: images left mounted by Luce processes that are no longer running (a crash, a forced quit)
    static func detachLeftovers() {
        let base = mountBase.resolvingSymlinksInPath().path
        for (_, point) in attached() {
            let real = URL(fileURLWithPath: point).resolvingSymlinksInPath().path
            guard real.hasPrefix(base + "/") else { continue }
            // LuceDiscImages/<pid>/<volume>: kept while that process lives
            let owner = real.dropFirst(base.count + 1).split(separator: "/").first.flatMap { Int32($0) }
            if let pid = owner, pid == getpid() || kill(pid, 0) == 0 || errno == EPERM { continue }
            detach(URL(fileURLWithPath: point), force: true)
        }
        // Empty folders of processes that are gone
        for name in (try? FileManager.default.contentsOfDirectory(atPath: mountBase.path)) ?? [] {
            guard let pid = Int32(name), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            rmdir(mountBase.appendingPathComponent(name).path)
        }
    }

    /// (image path, mount point) of every attached image
    private static func attached() -> [(String, String)] {
        guard let out = run(["info", "-plist"]).out,
              let plist = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        var r: [(String, String)] = []
        for img in images {
            let path = img["image-path"] as? String ?? ""
            for e in img["system-entities"] as? [[String: Any]] ?? [] {
                if let p = e["mount-point"] as? String { r.append((path, p)) }
            }
        }
        return r
    }

    private static func isUnder(_ point: URL, _ dir: URL) -> Bool {
        point.resolvingSymlinksInPath().path.hasPrefix(dir.resolvingSymlinksInPath().path + "/")
    }

    // MARK: hdiutil

    private static func attach(_ path: String, cancelled: () -> Bool) throws -> URL {
        let r = run(["attach", "-readonly", "-nobrowse", "-noautoopen", "-noverify",
                     "-mountroot", mountRoot.path, "-plist", path], cancelled: cancelled)
        if r.cancelled {
            // It may have mounted just before being stopped: nothing will use it, so it goes now
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            for (image, point) in attached()
            where URL(fileURLWithPath: image).resolvingSymlinksInPath().path == real && isUnder(URL(fileURLWithPath: point), mountRoot) {
                detach(URL(fileURLWithPath: point), force: true)
            }
            throw Failure.cancelled
        }
        // Already attached elsewhere (the user opened it in Finder): hdiutil refuses a second attach ("Resource busy"),
        // so that mount is used as it is. It is not under mountRoot, so Luce never detaches it
        if r.status != 0 {
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            if let (_, point) = attached().first(where: { URL(fileURLWithPath: $0.0).resolvingSymlinksInPath().path == real }) {
                return URL(fileURLWithPath: point, isDirectory: true)
            }
        }
        guard r.status == 0, let out = r.out,
              let plist = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let point = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            // "hdiutil: attach failed - no mountable file systems" → the part after the dash
            let msg = (r.err ?? "").split(separator: "\n").last.map(String.init) ?? ""
            let reason = msg.components(separatedBy: " - ").last?.trimmingCharacters(in: .whitespaces) ?? ""
            throw Failure.mount(reason)
        }
        return URL(fileURLWithPath: point, isDirectory: true)
    }

    private static func detach(_ point: URL, force: Bool) {
        var r = run(["detach", point.path] + (force ? ["-force"] : []))
        // Busy for a moment (a file handle closing, Spotlight looking at the new volume): wait, then force
        if r.status != 0, !force {
            Thread.sleep(forTimeInterval: 1)
            r = run(["detach", point.path, "-force"])
        }
        if r.status != 0 { print("[disc image] detach failed: \((r.err ?? "").trimmingCharacters(in: .whitespacesAndNewlines))") }
        // hdiutil normally removes the folder it mounted on; an empty one left behind is cleared here
        rmdir(point.path)   // removes only an empty folder: does nothing while the volume is still mounted
    }

    /// Images currently attached from under a folder (tests)
    static func attachedImages(under dir: URL) -> [String] {
        guard let out = run(["info", "-plist"]).out,
              let plist = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        let root = dir.resolvingSymlinksInPath().path
        return images.compactMap { $0["image-path"] as? String }
            .filter { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(root + "/") }
    }

    private struct Result { var status: Int32 = -1; var out: Data?; var err: String?; var cancelled = false }

    private static func run(_ args: [String], cancelled: () -> Bool = { false }) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        var res = Result()
        do { try p.run() } catch { res.err = "\(error)"; return res }
        // Read while it runs, so a full pipe never blocks it
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        while p.isRunning {
            if !res.cancelled, cancelled() { p.terminate(); res.cancelled = true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        group.wait()
        res.status = p.terminationStatus
        res.out = outData
        res.err = String(data: errData, encoding: .utf8)
        return res
    }
}

extension DiscImage {
    /// One hold on a mounted image, given back when this object goes away (also when a throwing init abandons it)
    final class Hold {
        let url: URL
        init(_ url: URL) { self.url = url }
        deinit { DiscImage.release(url) }
    }
}
