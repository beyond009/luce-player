// Library scanning: walks folders for video files (incremental: files with unchanged size and modification time are skipped), then probes them one by one in the background
// (duration, resolution, HDR/Dolby Vision, audio) and takes a cover frame.
// Folders on network shares: when not mounted, remounted from the saved smb:// address (the system shows a login dialog when needed); if the mount point changed, the path is updated.

import Foundation

final class LibraryScanner {
    static let shared = LibraryScanner(store: .shared)

    let store: LibraryStore
    private let queue = DispatchQueue(label: "library.scan", qos: .utility)
    private let probeQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()
    private let lock = NSLock()
    private var _status: String?
    private var running = false
    private var rescanRequested = false

    /// Scan status (for the UI), nil = idle
    var status: String? { lock.lock(); defer { lock.unlock() }; return _status }
    static let statusChanged = Notification.Name("LibraryScannerStatusChanged")

    init(store: LibraryStore) { self.store = store }

    private func setStatus(_ s: String?) {
        lock.lock(); _status = s; lock.unlock()
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.statusChanged, object: self) }
    }

    static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "avi", "ts", "m2ts", "mts",
                                               "wmv", "flv", "mpg", "mpeg", "vob", "ogv", "3gp", "mk3d",
                                               "iso"]   // Blu-ray images; other discs are left out after probing (DiscImage)

    // MARK: Adding folders

    /// Adds a folder; on a network share also saves smb://server/share/subpath so it can be remounted automatically later
    func addFolder(_ url: URL) {
        var remount: String?
        if let v = try? url.resourceValues(forKeys: [.volumeURLForRemountingKey, .volumeURLKey, .volumeIsLocalKey]),
           v.volumeIsLocal == false, let r = v.volumeURLForRemounting, let root = v.volume {
            let rel = url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count)
            remount = r.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                + rel.split(separator: "/").map { "/" + ($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)) }.joined()
        }
        guard let f = store.addFolder(path: url.standardizedFileURL.path, remountURL: remount) else { return }
        scan(folders: [f])
    }

    // MARK: Scanning

    func scanAll() { scan(folders: store.folders()) }

    func scan(folders: [LibraryFolder]) {
        lock.lock()
        if running { rescanRequested = true; lock.unlock(); return }
        running = true
        lock.unlock()
        queue.async { [self] in
            var total = ScanTotals()
            for f in folders { scanOne(f, &total) }
            setStatus(nil)
            print("[library] 扫描完成: 新增 \(total.added), 变化 \(total.changed), 缺失 \(total.missing), 不可用文件夹 \(total.unavailable)")
            fflush(stdout)
            lock.lock()
            running = false
            let again = rescanRequested
            rescanRequested = false
            lock.unlock()
            probePending()
            TMDBMatcher.shared.run { [weak self] s in self?.setStatus(s) }
            if again { scanAll() }
        }
    }

    private struct ScanTotals { var added = 0, changed = 0, missing = 0, unavailable = 0 }

    /// Server sync errors (by folder ID), shown next to the server name in the UI
    private var _serverErrors: [Int: String] = [:]
    var serverErrors: [Int: String] { lock.lock(); defer { lock.unlock() }; return _serverErrors }

    private func syncServer(_ f: LibraryFolder, _ a: ServerAccount, _ total: inout ScanTotals) {
        setStatus(String(localized: "正在同步 \(a.serverName)…"))
        var err: String?
        switch blockingAwait({ try await MediaServer.fetchItems(a) }) {
        case .success(let items):
            let r = store.applyRemote(folderID: f.id, items: items)
            store.setLastScan(f.id)
            total.added += r.added; total.missing += r.missing
            print("[server] \(a.kindName) \(a.serverName): \(items.count) 个视频, 新增 \(r.added), 缺失 \(r.missing)")
        case .failure(let e):
            // When unreachable, keep the existing contents (nothing marked missing) and only report it
            if case MediaServerError.unauthorized = e { err = String(localized: "登录已失效, 请重新登录") } else { err = e.localizedDescription }
            total.unavailable += 1
            print("[server] \(a.serverName) 同步失败: \(err!)")
        }
        lock.lock(); _serverErrors[f.id] = err; lock.unlock()
    }

    private func scanOne(_ folder: LibraryFolder, _ total: inout ScanTotals) {
        if let a = folder.server { syncServer(folder, a, &total); return }
        var f = folder
        if !FileManager.default.fileExists(atPath: f.path) {
            guard let r = f.remountURL, let u = URL(string: r) else { total.unavailable += 1; return }
            setStatus(String(localized: "正在连接 \(u.host ?? "")…"))
            guard let local = mountBlocking(u) else { total.unavailable += 1; return }
            if local.path != f.path {
                store.relocateFolder(f.id, to: local.path)
                f.path = local.path
            }
        }
        setStatus(String(localized: "正在扫描 \(f.name)…"))
        var files: [(path: String, size: Int, mtime: Double)] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: f.path, isDirectory: true), includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in true })
        else { total.unavailable += 1; return }
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true {
                let n = u.lastPathComponent.uppercased()
                // Blu-ray disc folder: one item, the folder holding BDMV (its main title; BluRay.swift)
                if n == "BDMV" {
                    en.skipDescendants()
                    let root = u.deletingLastPathComponent()
                    if !NameParser.isExtra(path: root.path), let t = BluRay.mainTitle(root) {
                        files.append((root.path, t.size, t.mtime))
                    }
                    continue
                }
                // DVD folders are not supported; skipped entirely
                if n == "VIDEO_TS" || n == "CERTIFICATE" { en.skipDescendants() }
                continue
            }
            guard v?.isRegularFile == true, Self.videoExtensions.contains(u.pathExtension.lowercased()),
                  !NameParser.isExtra(path: u.path) else { continue }
            files.append((u.path, v?.fileSize ?? 0, v?.contentModificationDate?.timeIntervalSince1970 ?? 0))
            if files.count % 200 == 0 { setStatus(String(localized: "正在扫描 \(f.name)… \(files.count)")) }
        }
        let r = store.applyScan(folderID: f.id, files: files)
        store.setLastScan(f.id)
        total.added += r.added; total.changed += r.changed; total.missing += r.missing
    }

    /// Waits on a background thread for a mount result from the main thread
    private func mountBlocking(_ url: URL) -> URL? {
        let sem = DispatchSemaphore(value: 0)
        var out: URL?
        DispatchQueue.main.async {
            NetSource.mount(url) { r in
                if case .success(let u) = r { out = u }
                sem.signal()
            }
        }
        sem.wait()
        return out
    }

    // MARK: Probing

    private var probing = false

    /// Probes every item not yet probed (in batches, two at a time)
    func probePending() {
        lock.lock()
        if probing { lock.unlock(); return }
        probing = true
        lock.unlock()
        queue.async { [self] in
            var done = 0
            while true {
                let batch = store.unprobedItems(limit: 20)
                if batch.isEmpty { break }
                for item in batch {
                    probeQueue.addOperation { [self] in
                        store.saveProbe(item.id, Self.probe(item, thumbsDir: store.thumbsDirectory))
                    }
                }
                probeQueue.waitUntilAllOperationsAreFinished()
                done += batch.count
                setStatus(String(localized: "正在读取视频信息… \(done)"))
                DispatchQueue.main.async { NotificationCenter.default.post(name: LibraryStore.didChange, object: self.store) }
            }
            setStatus(nil)
            lock.lock(); probing = false; lock.unlock()
            // Disc images are matched only once probed (LibraryStore.unmatchedItems); a no-op when nothing waits
            if done > 0 { TMDBMatcher.shared.run { [weak self] s in self?.setStatus(s) } }
        }
    }

    static func probe(_ item: MediaItem, thumbsDir: URL) -> LibraryStore.ProbeInfo {
        var p = LibraryStore.ProbeInfo()
        let d: Demuxer
        do { d = try Demuxer(url: item.url) } catch {
            // A disc image without a Blu-ray (installer, data or DVD disc): marked so the library leaves it out
            if case DemuxError.notVideoDisc = error { p.error = LibraryStore.notVideo; return p }
            p.error = "\(error)"
            return p
        }
        let i = d.info
        p.duration = i.duration > 0 ? i.duration : nil
        p.width = i.width; p.height = i.height
        p.codec = i.codec
        if let dv = i.dovi {
            p.hdr = "DV"; p.dv = dv.label
        } else if i.transfer.hasPrefix("PQ") {
            p.hdr = "HDR10"
        } else if i.transfer.hasPrefix("HLG") {
            p.hdr = "HLG"
        } else {
            p.hdr = "SDR"
        }
        if let a = d.audioTracks.first(where: { $0.isDefault }) ?? d.audioTracks.first {
            p.audio = "\(a.codec) \(a.channels)ch"
        }
        // Cover: at 20% of the running time (the start is often black or titles)
        let name = "\(item.id)-\(Int(Date().timeIntervalSince1970)).jpg"
        let at = i.duration > 0 ? min(i.duration * 0.2, max(i.duration - 1, 0)) : 0
        if Thumbnailer.write(demuxer: d, at: at, to: thumbsDir.appendingPathComponent(name)) { p.thumb = name }
        return p
    }
}
