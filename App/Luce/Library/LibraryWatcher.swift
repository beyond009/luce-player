// Keeps the library up to date while its window is open.
// - Folders on local disks: FSEvents. A few seconds after files in a folder stop changing, that folder is rescanned
//   (incremental: unchanged files are skipped).
// - Network shares and media servers: network file systems do not report changes, so mounted shares and servers are
//   rescanned every 15 minutes. A share that is not mounted is left alone (no login dialogs from a timer).
// Nothing runs while the window is closed; opening it rescans everything anyway.

import CoreServices
import Foundation

final class LibraryWatcher {
    private let store: LibraryStore
    private let scanner: LibraryScanner
    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private var pending = Set<Int>()
    private var debounce: DispatchWorkItem?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    /// Seconds without further changes before a changed folder is rescanned
    var settle: TimeInterval = 5
    static let networkInterval: TimeInterval = 15 * 60

    init(store: LibraryStore = .shared, scanner: LibraryScanner = .shared) {
        self.store = store
        self.scanner = scanner
    }

    deinit { stop() }

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        updateStream()
        observer = NotificationCenter.default.addObserver(forName: LibraryStore.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.updateStream()   // folders added or removed
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.networkInterval, repeats: true) { [weak self] _ in self?.refreshNetwork() }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        debounce?.cancel(); debounce = nil
        pending.removeAll()
        stopStream()
        watched = []
    }

    private static func real(_ path: String) -> String {
        let r = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return r.count > 1 && r.hasSuffix("/") ? String(r.dropLast()) : r
    }

    private static func isLocal(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    }

    private func updateStream() {
        let local = store.folders().filter { !$0.isServer && Self.isLocal($0.path) }.map(\.path).sorted()
        guard local != watched else { return }
        stopStream()
        watched = local
        guard !local.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<LibraryWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            me.changed(Array(list.prefix(count)))
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, local as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    private func stopStream() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    /// Paths reported by FSEvents (main queue): note which library folders they are in, rescan once things settle
    private func changed(_ paths: [String]) {
        // FSEvents reports real paths (/private/tmp…, not /tmp…): compare with symlinks resolved
        let folders = store.folders().filter { !$0.isServer }.map { f in (f.id, Self.real(f.path)) }
        for p in paths.map(Self.real) {
            for (id, root) in folders where p == root || p.hasPrefix(root + "/") { pending.insert(id) }
        }
        guard !pending.isEmpty else { return }
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let ids = self.pending
            self.pending.removeAll()
            let list = self.store.folders().filter { ids.contains($0.id) }
            print("[library] folders changed: \(list.map(\.name).joined(separator: ", "))"); fflush(stdout)
            self.scanner.scan(folders: list)
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }

    /// Mounted network shares and media servers (the timer)
    private func refreshNetwork() {
        let list = store.folders().filter { f in
            f.isServer || (FileManager.default.fileExists(atPath: f.path) && !Self.isLocal(f.path))
        }
        if !list.isEmpty { scanner.scan(folders: list) }
    }
}
