// Checks GitHub Releases for a newer Luce.
// - Manual check: Luce menu → Check for Updates…, or the button in Settings → Playback.
// - Automatic checks (at most once a day) run only after the user agreed. Luce asks once, on the second launch
//   (as Sparkle does), because the README promises no network traffic the user did not ask for.
// Only the GitHub API is contacted; the request carries nothing but the "Luce/<version>" User-Agent.
// An update found automatically is not shown while a video is playing; it appears within 10 minutes of stopping.

import AppKit

@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    static let autoKey = "autoUpdateCheck"           // Bool; absent = not asked yet
    static let lastCheckKey = "lastUpdateCheck"      // Date of the last successful check
    static let skippedKey = "skippedUpdateVersion"   // tag the user chose to skip (automatic checks only)
    static let launchesKey = "launchCount"

    /// Tests point this at a local file server: -updateFeedURL http://127.0.0.1:8000/releases.json
    static var feedURL: URL {
        UserDefaults.standard.string(forKey: "updateFeedURL").flatMap(URL.init(string:))
            ?? URL(string: "https://api.github.com/repos/beyond009/luce-player/releases?per_page=10")!
    }
    static var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// True while a video is playing: automatic results wait until it stops
    var isBusy: () -> Bool = { false }

    private var timer: Timer?
    private var checking = false
    private var pending: Release?

    struct Release {
        let version: [Int]
        let tag: String
        let page: URL
        var display: String { version.map(String.init).joined(separator: ".") }
    }

    // MARK: Versions

    /// "v0.1.3", "0.2", "1.0.0-beta" → [0, 1, 3], [0, 2], [1, 0, 0]; nil if it isn't a version
    nonisolated static func parse(_ s: String) -> [Int]? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.first == "v" || t.first == "V" { t.removeFirst() }
        let core = t.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }

    nonisolated static func isNewer(_ a: [Int], than b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The highest-versioned published release in a GitHub "list releases" answer (pre-releases count:
    /// every Luce release so far is one). Drafts and tags that aren't versions are ignored.
    nonisolated static func newest(in data: Data) throws -> Release? {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        var best: Release?
        for r in list where (r["draft"] as? Bool) != true {
            guard let tag = r["tag_name"] as? String, let v = parse(tag),
                  let page = (r["html_url"] as? String).flatMap(URL.init(string:)) else { continue }
            if best == nil || isNewer(v, than: best!.version) { best = Release(version: v, tag: tag, page: page) }
        }
        return best
    }

    // MARK: Scheduling

    /// Called once at launch (not for scripted test runs). `canAsk`: nothing was opened at launch, so a
    /// question won't interrupt a video that is about to start.
    func appLaunched(canAsk: Bool) {
        let d = UserDefaults.standard
        let n = d.integer(forKey: Self.launchesKey) + 1
        d.set(n, forKey: Self.launchesKey)
        if d.object(forKey: Self.autoKey) == nil {
            if n >= 2 && canAsk {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.askPermission() }
            }
            return
        }
        settingChanged()
    }

    /// Starts or stops automatic checks after the setting changed
    func settingChanged() {
        timer?.invalidate()
        timer = nil
        guard UserDefaults.standard.bool(forKey: Self.autoKey) else { return }
        // Not right at launch: an alert shown while the library window is still coming up was dismissed at once
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.tick() }
        // Every 10 minutes: shows a result held back during playback soon after it stops, and runs the daily
        // check on a Mac that stays awake. Only the clock is read here; the network is used once a day at most.
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if let p = pending, !isBusy() {
            pending = nil
            offer(p, manual: false)
            return
        }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(last) >= 24 * 3600 { check(manual: false) }
    }

    private func askPermission() {
        guard UserDefaults.standard.object(forKey: Self.autoKey) == nil else { return }
        let a = NSAlert()
        a.messageText = String(localized: "自动检查更新？")
        a.informativeText = String(localized: "Luce 每天最多向 GitHub 查询一次是否有新版本，不发送其他任何信息。以后可以在“设置 → 播放”里更改。")
        a.addButton(withTitle: String(localized: "自动检查"))
        a.addButton(withTitle: String(localized: "不检查"))
        let yes = a.runModal() == .alertFirstButtonReturn
        UserDefaults.standard.set(yes, forKey: Self.autoKey)
        settingChanged()
    }

    // MARK: Checking

    func check(manual: Bool) {
        guard !checking else { return }
        checking = true
        var req = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Luce/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        Task { [weak self] in
            let result: Result<Release?, Error>
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 200   // file:// in tests has no status
                guard status == 200 else { throw URLError(.badServerResponse) }
                result = .success(try Self.newest(in: data))
            } catch {
                result = .failure(error)
            }
            // Alerts run a modal loop: start it from a plain main-queue callback, not inside the Task's
            // continuation (from there the alert was dismissed again right after it appeared)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                self.handle(result, manual: manual)
            }
        }
    }

    private func handle(_ result: Result<Release?, Error>, manual: Bool) {
        let current = Self.parse(Self.currentVersion) ?? [0]
        switch result {
        case .failure(let e):
            print("[update] check failed: \(e.localizedDescription)")
            guard manual else { return }
            let a = NSAlert()
            a.messageText = String(localized: "无法检查更新")
            a.informativeText = e.localizedDescription
            a.runModal()
        case .success(let r):
            UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
            if let r, Self.isNewer(r.version, than: current) {
                print("[update] \(r.tag) is available (running \(Self.currentVersion))")
                if !manual {
                    if UserDefaults.standard.string(forKey: Self.skippedKey) == r.tag { return }
                    if isBusy() { pending = r; return }
                }
                offer(r, manual: manual)
            } else {
                print("[update] up to date (\(Self.currentVersion))")
                guard manual else { return }
                let a = NSAlert()
                a.messageText = String(localized: "Luce 已是最新版本")
                a.informativeText = String(localized: "当前版本 \(Self.currentVersion) 是最新的发布版。")
                a.runModal()
            }
        }
    }

    private func offer(_ r: Release, manual: Bool) {
        let a = NSAlert()
        a.messageText = String(localized: "Luce \(r.display) 已发布")
        a.informativeText = String(localized: "当前版本是 \(Self.currentVersion)。更新说明和下载在 GitHub 发布页上。")
        a.addButton(withTitle: String(localized: "查看新版本"))
        a.addButton(withTitle: String(localized: "以后再说"))
        if !manual { a.addButton(withTitle: String(localized: "跳过这个版本")) }
        let choice = a.runModal()
        print("[update] offer \(r.tag): \(choice.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 1)")
        switch choice {
        case .alertFirstButtonReturn: NSWorkspace.shared.open(r.page)
        case .alertThirdButtonReturn: UserDefaults.standard.set(r.tag, forKey: Self.skippedKey)
        default: break
        }
    }
}
