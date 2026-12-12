// Blu-ray disc folders (BDMV backups, unencrypted): finds the main title and how to open it.
// - The main title is the playlist (BDMV/PLAYLIST/*.mpls) with the longest running time, counting each clip once
//   (some discs pad decoy playlists by repeating clips). Playlists whose clips are missing are ignored.
// - One clip: the .m2ts is opened directly. Several clips (seamless branching, multi-part films): an ffconcat list
//   with the clips in playlist order, opened with FFmpeg's concat demuxer.
// - M2TS carries no language tags; the playlist's stream table (STN) has them, by PID.
// Menus, angles, chapters from playlist marks and BD-J are not supported. Layout follows libbluray's mpls_parse.c.

import Foundation

enum BluRay {
    struct Clip: Equatable {
        let name: String        // "00001"
        let inTime: UInt32      // 45 kHz
        let outTime: UInt32
        var duration: Double { Double(outTime &- inTime) / 45000 }
    }

    struct Playlist {
        var clips: [Clip] = []
        /// Stream languages from the first play item's STN table: PID → ISO 639-2
        var languages: [Int: String] = [:]
        /// Audio and subtitle (PG / text) PIDs in the table's order, for discs where PIDs cannot be matched
        var audioPIDs: [Int] = []
        var subtitlePIDs: [Int] = []
        var duration: Double { clips.reduce(0) { $0 + $1.duration } }
        /// Running time counting each clip once
        var uniqueDuration: Double {
            var seen = Set<String>()
            return clips.reduce(0) { $0 + (seen.insert($1.name).inserted ? $1.duration : 0) }
        }
    }

    struct Title {
        let root: URL
        let playlist: String       // "00800.mpls"
        let clips: [URL]
        let durations: [Double]
        let info: Playlist
        /// Total size of the clips (each counted once)
        let size: Int
        /// Latest modification time of the clips
        let mtime: Double
    }

    // MARK: Finding discs

    /// The disc folder (the one holding BDMV) for a URL that is the disc folder, its BDMV folder, or a file inside BDMV
    static func discRoot(for url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let u = url.standardizedFileURL
        if isDiscRoot(u.path) { return u }
        // Inside BDMV: the folder above the last BDMV component
        let comps = u.pathComponents
        guard let i = comps.lastIndex(where: { $0.uppercased() == "BDMV" }), i > 0 else { return nil }
        let root = URL(fileURLWithPath: NSString.path(withComponents: Array(comps[..<i])), isDirectory: true)
        return isDiscRoot(root.path) ? root : nil
    }

    /// The folder holds BDMV/PLAYLIST and BDMV/STREAM
    static func isDiscRoot(_ path: String) -> Bool {
        var dir: ObjCBool = false
        let b = (path as NSString).appendingPathComponent("BDMV")
        return FileManager.default.fileExists(atPath: (b as NSString).appendingPathComponent("PLAYLIST"), isDirectory: &dir) && dir.boolValue
            && FileManager.default.fileExists(atPath: (b as NSString).appendingPathComponent("STREAM"), isDirectory: &dir) && dir.boolValue
    }

    // MARK: Main title

    private static let cacheLock = NSLock()
    private static var cache: [String: Title] = [:]

    /// The main title of a disc folder, or nil when no playlist has all its clips present
    static func mainTitle(_ root: URL) -> Title? {
        let key = root.standardizedFileURL.path
        cacheLock.lock(); let hit = cache[key]; cacheLock.unlock()
        if let hit, hit.clips.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return hit }
        let bdmv = root.appendingPathComponent("BDMV")
        let stream = bdmv.appendingPathComponent("STREAM")
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: bdmv.appendingPathComponent("PLAYLIST").path) else { return nil }
        // Clip files by upper-cased base name (backups may change the case)
        var files: [String: URL] = [:]
        for f in (try? fm.contentsOfDirectory(atPath: stream.path)) ?? [] where ["m2ts", "mts"].contains((f as NSString).pathExtension.lowercased()) {
            files[(f as NSString).deletingPathExtension.uppercased()] = stream.appendingPathComponent(f)
        }
        var best: (name: String, pl: Playlist)?
        for n in names.sorted() where (n as NSString).pathExtension.lowercased() == "mpls" {
            guard let data = fm.contents(atPath: bdmv.appendingPathComponent("PLAYLIST").appendingPathComponent(n).path),
                  let pl = parseMPLS(data), !pl.clips.isEmpty,
                  pl.clips.allSatisfy({ files[$0.name.uppercased()] != nil }) else { continue }
            if best == nil || pl.uniqueDuration > best!.pl.uniqueDuration + 0.5 { best = (n, pl) }
        }
        guard let best else { return nil }
        let urls = best.pl.clips.map { files[$0.name.uppercased()]! }
        var size = 0, mtime = 0.0, seen = Set<URL>()
        for u in urls where seen.insert(u).inserted {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            size += v?.fileSize ?? 0
            mtime = max(mtime, v?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }
        let t = Title(root: root, playlist: best.name, clips: urls, durations: best.pl.clips.map(\.duration), info: best.pl, size: size, mtime: mtime)
        cacheLock.lock(); cache[key] = t; cacheLock.unlock()
        return t
    }

    // MARK: Opening

    /// What FFmpeg should open: the clip itself, or an ffconcat list of the clips (format "concat")
    static func input(for t: Title) -> (path: String, format: String?) {
        if t.clips.count == 1 { return (t.clips[0].path, nil) }
        var s = "ffconcat version 1.0\n"
        for (u, d) in zip(t.clips, t.durations) {
            s += "file '\(u.path.replacingOccurrences(of: "'", with: "'\\''"))'\n"
            if d > 0 { s += "duration \(String(format: "%.6f", d))\n" }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LuceDisc", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = String(format: "%08x", UInt32(truncatingIfNeeded: (t.root.path + t.playlist).hashValue)) + ".ffconcat"
        let f = dir.appendingPathComponent(name)
        try? s.write(to: f, atomically: true, encoding: .utf8)
        return (f.path, "concat")
    }

    // MARK: MPLS

    static func parseMPLS(_ d: Data) -> Playlist? {
        let b = [UInt8](d)
        guard b.count >= 40, b[0] == 0x4D, b[1] == 0x50, b[2] == 0x4C, b[3] == 0x53 else { return nil }   // "MPLS"
        func u8(_ i: Int) -> Int { i < b.count ? Int(b[i]) : 0 }
        func u16(_ i: Int) -> Int { u8(i) << 8 | u8(i + 1) }
        func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) << 16 | UInt32(u16(i + 2)) }
        func str(_ i: Int, _ n: Int) -> String { i + n <= b.count ? String(decoding: b[i..<i + n], as: UTF8.self) : "" }
        let list = Int(u32(8))
        guard list + 10 <= b.count else { return nil }
        let count = u16(list + 6)
        var pl = Playlist()
        var p = list + 10
        for k in 0..<count {
            guard p + 2 <= b.count else { return nil }
            let len = u16(p)
            let start = p + 2
            guard start + len <= b.count, len >= 32 else { return nil }
            let multiAngle = u8(start + 10) & 0x10 != 0    // after 11 reserved bits: is_multi_angle, then 4-bit connection_condition
            pl.clips.append(Clip(name: str(start, 5), inTime: u32(start + 12), outTime: u32(start + 16)))
            var q = start + 32      // after UO mask (8), random access (1), still mode (1), still time (2)
            if multiAngle {
                let angles = max(1, u8(q)); q += 2 + (angles - 1) * 10
            }
            if k == 0 { parseSTN(b, at: q, into: &pl) }
            p = start + len
        }
        return pl
    }

    /// STN table: primary video, primary audio, PG (+ PiP PG) entries; each is a stream entry and its attributes
    private static func parseSTN(_ b: [UInt8], at start: Int, into pl: inout Playlist) {
        func u8(_ i: Int) -> Int { i < b.count ? Int(b[i]) : 0 }
        func u16(_ i: Int) -> Int { u8(i) << 8 | u8(i + 1) }
        guard start + 16 <= b.count else { return }
        let nVideo = u8(start + 4), nAudio = u8(start + 5), nPG = u8(start + 6), nPipPG = u8(start + 10)
        var p = start + 16
        func entry() -> (pid: Int, lang: String)? {
            guard p < b.count else { return nil }
            let elen = u8(p), etype = u8(p + 1)
            var pid = 0
            switch etype {
            case 1: pid = u16(p + 2)
            case 2, 4: pid = u16(p + 4)
            case 3: pid = u16(p + 3)
            default: break
            }
            p += 1 + elen
            guard p < b.count else { return nil }
            let alen = u8(p), coding = u8(p + 1)
            var lang = ""
            switch coding {
            case 0x03, 0x04, 0x80...0x86, 0xA1, 0xA2: lang = String(decoding: b[min(p + 3, b.count)..<min(p + 6, b.count)], as: UTF8.self)
            case 0x90, 0x91: lang = String(decoding: b[min(p + 2, b.count)..<min(p + 5, b.count)], as: UTF8.self)
            case 0x92: lang = String(decoding: b[min(p + 3, b.count)..<min(p + 6, b.count)], as: UTF8.self)
            default: break
            }
            p += 1 + alen
            return (pid, lang.trimmingCharacters(in: .whitespaces.union(.controlCharacters)).lowercased())
        }
        for _ in 0..<nVideo { guard entry() != nil else { return } }
        for _ in 0..<nAudio {
            guard let e = entry() else { return }
            pl.audioPIDs.append(e.pid)
            if !e.lang.isEmpty { pl.languages[e.pid] = e.lang }
        }
        for _ in 0..<(nPG + nPipPG) {
            guard let e = entry() else { return }
            pl.subtitlePIDs.append(e.pid)
            if !e.lang.isEmpty { pl.languages[e.pid] = e.lang }
        }
    }
}
