// Blu-ray disc images (.iso): mounted read-only with hdiutil(1), the documented disk-image tool that ships with macOS,
// then played as a BDMV folder (BluRay.swift). Mounts are hidden from Finder (-nobrowse) and live under a folder of our
// own, so ones left behind by a crash can be found and detached at the next launch.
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

    /// Where images are mounted: inside the per-user temporary folder
    static let mountRoot: URL = {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("LuceDiscImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    private struct Mount { var point: URL; var users: Int; var generation: Int }
    private static let lock = NSLock()          // guards mounts
    private static let attachLock = NSLock()    // one hdiutil attach at a time, so one image is never mounted twice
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
        lock.unlock()
        if cancelled() { throw Failure.cancelled }
        let point = try attach(key, cancelled: cancelled)
        lock.lock()
        generation += 1
        mounts[key] = Mount(point: point, users: 1, generation: generation)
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
            lock.lock()
            // Still unused, and not unmounted and mounted again meanwhile
            guard let m = mounts[key], m.users <= 0, m.generation == gen else { lock.unlock(); return }
            mounts[key] = nil
            lock.unlock()
            detach(m.point, force: false)
        }
    }

    /// At quit: everything we mounted
    static func detachAll() {
        lock.lock()
        let points = mounts.values.map(\.point)
        mounts.removeAll()
        lock.unlock()
        for p in points { detach(p, force: true) }
    }

    /// At launch: images left mounted under our folder by a previous run that did not quit normally
    static func detachLeftovers() {
        let root = mountRoot.resolvingSymlinksInPath().path
        guard let out = run(["info", "-plist"]).out,
              let plist = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return }
        for img in images {
            for e in img["system-entities"] as? [[String: Any]] ?? [] {
                guard let p = e["mount-point"] as? String else { continue }
                let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
                if real.hasPrefix(root + "/") { detach(URL(fileURLWithPath: p), force: true) }
            }
        }
    }

    // MARK: hdiutil

    private static func attach(_ path: String, cancelled: () -> Bool) throws -> URL {
        let r = run(["attach", "-readonly", "-nobrowse", "-noautoopen", "-noverify",
                     "-mountroot", mountRoot.path, "-plist", path], cancelled: cancelled)
        if r.cancelled {
            // It may have mounted just before being stopped: nothing will use it
            throw Failure.cancelled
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
