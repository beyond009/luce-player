// App entry: menu bar, opening files (⌘O / dropping on the Dock icon / Finder "Open With" / command line), opening network addresses (⇧⌘O)
//
// Command line (testing): Luce.app/Contents/MacOS/Luce <file or URL> [--seconds N] [--seek-test when:target]
//                  [--no-passthrough] [--audio N] [--sub N] [--info] [--sw (force software decoding)]
//                  [--do action@seconds ...]  e.g. --do playNext@3 --do speedUp@5

import AppKit

/// Started by a test script (--seconds / --seek-test / --do): leave no trace in the user's Recent list or resume positions
var isScriptedRun = false

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var player: PlayerWindowController!
    private var library: LibraryWindowController!
    private var showLibraryAtLaunch = false
    private var libraryAdd: [String] = []
    private var serverAdd: [(String, String)] = []
    private var libraryPlay: String?
    private var libraryOpen: String?
    private var librarySection: String?
    private var libraryRematch: String?
    private var libraryShares = false
    private var libraryRematchApply: [String] = []
    private var pendingURLs: [URL] = []
    private var launched = false
    private var forgetRecents: String?

    // Command-line arguments
    private var argPath: String?
    private var quitAfter: Double?
    private var seekTest: (at: Double, to: Double)?
    private var pickAudio: Int?
    private var pickSub: Int?
    private var pickSub2: Int?
    private var showInfo = false
    private var actions: [(name: String, at: Double)] = []
    private var testOptionsApplied = false

    override init() {
        super.init()
        Migration.run()   // Settings and library from the old name HDRPlayer are moved over
        Prefs.registerDefaults()
        Screenshot.registerDefaults()
        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let a = args.removeFirst()
            switch a {
            case "--seconds": quitAfter = Double(args.removeFirst()); isScriptedRun = true
            case "--forget-recents":   // maintenance: drop Recent / resume entries whose path contains this text, then quit
                forgetRecents = args.removeFirst()
            case "--seek-test":
                isScriptedRun = true
                let p = args.removeFirst().split(separator: ":").compactMap { Double($0) }
                if p.count == 2 { seekTest = (p[0], p[1]) }
            case "--no-passthrough": allowPassthrough = false
            case "--sw": forceSoftwareDecode = true
            case "--audio": pickAudio = Int(args.removeFirst())
            case "--sub": pickSub = Int(args.removeFirst())
            case "--sub2": pickSub2 = Int(args.removeFirst())   // second subtitle: n-th entry of the subtitle menu, 0 = off
            case "--info": showInfo = true
            case "--library": showLibraryAtLaunch = true
            case "--library-add":   // Testing: add a folder to the library and scan it
                libraryAdd.append(args.removeFirst()); showLibraryAtLaunch = true
            case "--server-add":    // Testing: --server-add address user; the password is in the environment variable LUCE_SERVER_PW
                serverAdd.append((args.removeFirst(), args.removeFirst())); showLibraryAtLaunch = true
            case "--library-play":  // Testing: after the library syncs, play the first item whose title contains this text
                libraryPlay = args.removeFirst()
            case "--library-section":   // Testing: movies / shows / all
                librarySection = args.removeFirst()
            case "--library-open":  // Testing: open the detail page (film) or show page
                libraryOpen = args.removeFirst()
            case "--library-shares":   // testing: open the network share sheet
                libraryShares = true; showLibraryAtLaunch = true
            case "--library-rematch":   // Testing: open the rematch window
                libraryRematch = args.removeFirst()
            case "--library-rematch-apply":   // Testing: "title=search[@year]" rematches to the first search result; "title=" unmatches
                libraryRematchApply.append(args.removeFirst())
            case "--do":   // Testing: --do action@seconds, e.g. --do speedUp@2 (the action is a menu action's method name)
                isScriptedRun = true
                let p = args.removeFirst().split(separator: "@")
                if p.count == 2, let t = Double(p[1]) { actions.append((String(p[0]), t)) }
            default:
                if a.hasPrefix("-") { if !args.isEmpty && !args[0].hasPrefix("-") { args.removeFirst() } }  // System arguments, e.g. -NSDocumentRevisionsDebugMode YES
                else { argPath = a }
            }
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        if let pattern = forgetRecents {
            let keep = NSDocumentController.shared.recentDocumentURLs.filter { !$0.path.contains(pattern) }
            NSDocumentController.shared.clearRecentDocuments(nil)
            ResumeStore.forget(matching: pattern)
            // Also bring back files that have a saved position (they may have been pushed out of the short Recent list)
            let saved = ResumeStore.savedFiles().filter { u in !keep.contains { $0.path == u.path } }
            for u in saved + keep.reversed() { NSDocumentController.shared.noteNewRecentDocumentURL(u) }   // oldest first keeps the order
            print("[forget-recents] kept \(keep.count), restored \(saved.count) recent files")
            NSApp.terminate(nil)
            return
        }
        NSApp.mainMenu = buildMenu()
        player = PlayerWindowController()
        HangWatch.shared.context = { [weak self] in
            guard let self else { return "" }
            if NSApp.keyWindow === self.library.window { return "library" }
            guard let p = self.player, p.window?.isVisible == true else { return "" }
            return p.engine == nil ? "opening" : (p.engine?.playing == true ? "playing" : "paused")
        }
        HangWatch.shared.start()
        DispatchQueue.global(qos: .utility).async { DiscImage.detachLeftovers() }
        PlayerTarget.shared.player = player
        library = LibraryWindowController { [weak self] url, start in self?.player.open(url, startAt: start) }
        player.libraryNavigation = { [weak self] url in
            MainActor.assumeIsolated { self?.library.model.episodeNavigation(for: url) ?? .notLibraryEpisode }
        }
        player.libraryOpenTarget = { [weak self] id in
            MainActor.assumeIsolated { self?.library.model.openTarget(forItemID: id) }
        }
        player.libraryUpcomingURLs = { [weak self] id in
            MainActor.assumeIsolated { self?.library.model.upcomingEpisodeURLs(afterItemID: id) ?? [] }
        }
        player.libraryMetadata = { [weak self] url in
            MainActor.assumeIsolated { self?.library.model.tmdbMetadata(for: url) }
        }
        player.libraryMetadataByID = { [weak self] id in
            MainActor.assumeIsolated { self?.library.model.tmdbMetadata(forItemID: id) }
        }
        player.librarySubtitleScope = { [weak self] url in
            MainActor.assumeIsolated { self?.library.model.subtitleScope(for: url) }
        }
        launched = true

        if let p = argPath {
            pendingURLs.insert(p.contains("://") ? (NetSource.parse(p) ?? URL(fileURLWithPath: p)) : URL(fileURLWithPath: p), at: 0)
        }
        // Test options take effect after the first file opens (network addresses take time to open)
        player.onOpened = { [weak self] in
            guard let self, !self.testOptionsApplied else { return }
            self.testOptionsApplied = true
            self.applyTestOptions()
        }
        // A file that fails to open ends the test on time too (the 45 s fallback below is for slow network addresses)
        player.onOpenFailed = { [weak self] in
            guard let self, let q = self.quitAfter, !self.testOptionsApplied else { return }
            self.testOptionsApplied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + q) { Self.scriptedQuit() }
        }
        // Play the file if one was opened, otherwise show the library
        if let url = pendingURLs.first { openURL(url) } else { showLibraryAtLaunch = true }
        UpdateChecker.shared.isBusy = { [weak self] in
            guard let p = self?.player else { return false }
            return p.window?.isVisible == true && p.engine?.playing == true
        }
        if !isScriptedRun { UpdateChecker.shared.appLaunched(canAsk: pendingURLs.isEmpty) }
        if showLibraryAtLaunch { library.showAndRefresh() }
        if let err = LibraryStore.shared.recoveredFromError {
            // The library database was damaged: a fresh one was started, the old file kept next to it
            let a = NSAlert()
            a.messageText = String(localized: "片库数据库已损坏，已新建片库")
            a.informativeText = String(localized: "原来的文件已保留为 library.sqlite.broken-*，位于“应用程序支持/Luce”文件夹。需要重新添加片库文件夹。") + "\n\n" + err
            a.runModal()
        }
        for p in libraryAdd { LibraryScanner.shared.addFolder(URL(fileURLWithPath: p)) }
        for (addr, user) in serverAdd {
            let model = library.model
            Task { @MainActor in
                do { try await model.addServer(address: addr, user: user, password: ProcessInfo.processInfo.environment["LUCE_SERVER_PW"] ?? "") }
                catch { print("[server] 登录 \(addr) 失败: \(error.localizedDescription)") }
            }
        }
        if libraryShares {
            let model = library.model
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.showingShares = true }
        }
        if let s = librarySection {
            library.model.section = ["movies": .movies, "shows": .shows, "all": .all][s] ?? .home
        }
        for (q, rematch) in [(libraryOpen, false), (libraryRematch, true)] {
            guard let q else { continue }
            let model = library.model
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                model.reload()
                guard let i = model.items.first(where: { $0.title.contains(q) || $0.searchTitle.contains(q) }) else { print("[test] 片库里没有 \(q)"); return }
                model.open(i)
                if rematch {
                    let all = i.kind == .episode ? (model.show(i.showKey)?.episodes ?? [i]) : [i]
                    model.rematchTarget = RematchTarget(items: all)
                }
            }
        }
        if !libraryRematchApply.isEmpty {
            let model = library.model, specs = libraryRematchApply
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                for spec in specs {
                    model.reload()
                    let parts = spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    guard let i = model.items.first(where: { $0.title.contains(parts[0]) || $0.searchTitle.contains(parts[0]) }) else { print("[test] 没有 \(parts[0])"); continue }
                    let target = RematchTarget(items: i.kind == .episode ? (model.show(i.showKey)?.episodes ?? [i]) : [i])
                    if parts[1].isEmpty { model.unmatch(target); print("[test] \(parts[0]) 取消匹配"); continue }
                    let qy = parts[1].split(separator: "@").map(String.init)
                    guard let m = try? await TMDB.search(qy[0], tv: target.isShow, year: qy.count > 1 ? Int(qy[1]) : nil).first else { print("[test] 搜不到 \(parts[1])"); continue }
                    await model.rematch(target, to: m)
                    print("[test] \(parts[0]) → \(m.title) \(m.year ?? 0)")
                }
            }
        }
        if let q = libraryPlay {
            let model = library.model
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                model.reload()
                // "jellyfin:title" / "emby:title" look only on servers of that kind
                let parts = q.split(separator: ":", maxSplits: 1).map(String.init)
                let kind = parts.count == 2 ? parts[0] : nil, name = parts.last!
                if let i = model.items.first(where: { ($0.title.contains(name) || ($0.episodeName ?? "").contains(name))
                                                      && (kind == nil || model.account($0.folderID)?.kind == kind) }) {
                    print("[test] 播放 \(i.title) \(i.episodeLabel ?? "") 从 \(i.position) 秒")
                    // LUCE_TEST_VERSION=n: play the n-th version of a multi-version server item
                    if let n = ProcessInfo.processInfo.environment["LUCE_TEST_VERSION"].flatMap(Int.init) {
                        Task { @MainActor in
                            let v = await model.versions(of: i)
                            if n < v.count { model.versionChoice[i.id] = v[n].id; print("[test] version \(v[n].label)") }
                            model.play(i)
                        }
                        return
                    }
                    model.play(i)
                } else { print("[test] 片库里没有 \(q)") }
            }
        }
        // Tests must still end when nothing opens (e.g. the network is unreachable)
        if let q = quitAfter { DispatchQueue.main.asyncAfter(deadline: .now() + q + (pendingURLs.isEmpty ? 0 : 45)) { Self.scriptedQuit() } }
        pendingURLs.removeAll()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyTestOptions() {
        if showInfo { player.toggleInfo(nil) }
        if let d = player.demuxer {
            if let n = pickAudio, n >= 0 {
                player.engine?.selectAudio(n > 0 && n <= d.audioTracks.count ? d.audioTracks[n - 1].index : -1)
            }
            if let n = pickSub, n >= 0 {
                player.engine?.selectSubtitle(n > 0 && n <= d.subtitleTracks.count ? d.subtitleTracks[n - 1].index : -1)
            }
            if let n = pickSub2 {   // after the main choice has reached the reading thread
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.player.selectSecondSubtitle(menuPosition: n) }
            }
        }
        if let s = seekTest {
            DispatchQueue.main.asyncAfter(deadline: .now() + s.at) { [weak self] in self?.player.engine?.seek(to: s.to) }
        }
        for a in actions {
            DispatchQueue.main.asyncAfter(deadline: .now() + a.at) { [weak self] in
                guard let p = self?.player else { return }
                let sel = NSSelectorFromString(a.name + ":")
                if p.responds(to: sel) { p.perform(sel, with: nil); print("do \(a.name) @\(a.at)") }
                else if let me = self, me.responds(to: sel) { me.perform(sel, with: nil); print("do app.\(a.name) @\(a.at)") }   // e.g. showSettings
                else if let w = p.window, w.responds(to: sel) { w.perform(sel, with: nil); print("do window.\(a.name) @\(a.at)") }   // e.g. toggleFullScreen
                else { print("unknown action \(a.name)") }
            }
        }
        if let q = quitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + q) { [weak self] in
                // Testing: with --info, print the info panel before quitting (for the format test script)
                if let self, self.showInfo {
                    print("[info]\n" + self.player.playerView.infoLabel.stringValue + "\n[/info]")
                    if let e = self.player.engine {
                        print(String(format: "[state] position %.1f playing %@ aspect %@", e.currentTime, e.playing ? "yes" : "no",
                                     self.player.playerView.aspectMode.title))
                    }
                    fflush(stdout)
                }
                Self.scriptedQuit()
            }
        }
    }

    /// End of a --seconds run. An alert (e.g. a file that can't be played) holds the quit back, so it is closed first
    private static func scriptedQuit() {
        for w in NSApp.windows { if let s = w.attachedSheet { w.endSheet(s) } }
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    // Finder "Open With", dropping on the Dock icon, Open Recent
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if launched { openURL(url) } else { pendingURLs.append(url) }
    }

    private func openURL(_ url: URL) {
        player.open(url)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { library.showAndRefresh() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        player?.savePosition()
        DiscImage.detachAll()
    }

    @objc func openDocument(_ sender: Any?) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = false
        p.canChooseDirectories = true    // Blu-ray disc folders (BDMV)
        // No type restriction: MKV and other extensions are not among the system's video types
        if p.runModal() == .OK, let url = p.url { openURL(url) }
    }

    @objc func openNetworkDocument(_ sender: Any?) {
        OpenURLPanel.run(for: player.window) { [weak self] u in self?.openURL(u) }
    }

    /// About: TMDB requires credit as the source of the film data
    @objc func copyDiagnostics(_ sender: Any?) { player.copyDiagnostics(sender) }

    /// Copies the diagnostics first, so the report can be pasted straight into the new issue
    @objc func reportIssue(_ sender: Any?) {
        player.copyDiagnostics(sender)
        NSWorkspace.shared.open(Diagnostics.issuesURL)
    }

    @objc func openWebsite(_ sender: Any?) { NSWorkspace.shared.open(URL(string: "https://luce.d0d0d9.org/")!) }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSMutableAttributedString(string: String(localized: "电影和剧集资料、图片来自 TMDB。\n"), attributes: [.font: NSFont.systemFont(ofSize: 11)])
        credits.append(NSAttributedString(string: "This product uses the TMDB API but is not endorsed or certified by TMDB.",
                                          attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        credits.append(NSAttributedString(string: "\nwww.themoviedb.org", attributes: [.font: NSFont.systemFont(ofSize: 11),
                                          .link: URL(string: "https://www.themoviedb.org")!]))
        credits.setAlignment(.center, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The user's own TMDB token. Builds with a built-in token: usually left empty, empty = use the built-in one;
    /// builds without one (self-built from the open-source repository): the library gets TMDB details only once it is filled in
    @MainActor @objc func editTMDBToken(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = String(localized: "TMDB 令牌")
        if TMDB.hasBuiltInToken {
            a.informativeText = String(localized: "片库用 TMDB 获取片名、海报和简介 (语言跟随界面)。一般不用填, app 自带了一个。\n如果提示令牌无效, 可以在 themoviedb.org → 设置 → API 申请自己的, 把“API 读访问令牌”或“API 密钥”填在这里。留空则用自带的。")
        } else {
            a.informativeText = String(localized: "片库用 TMDB 获取片名、海报和简介 (语言跟随界面)。这个版本没有自带令牌, 需要你免费申请一个: 注册 themoviedb.org 后, 在 设置 → API 里申请, 把“API 读访问令牌”或“API 密钥”填在这里。\n不填的话片库照常可用, 封面用视频截图。")
        }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.stringValue = TMDB.userToken ?? ""
        field.placeholderString = TMDB.hasBuiltInToken ? String(localized: "留空使用自带的令牌") : String(localized: "粘贴 API 读访问令牌或 API 密钥")
        a.accessoryView = field
        a.addButton(withTitle: String(localized: "保存"))
        a.addButton(withTitle: String(localized: "取消"))
        a.addButton(withTitle: String(localized: "打开 TMDB 申请页"))
        a.window.initialFirstResponder = field
        let r = a.runModal()
        if r == .alertThirdButtonReturn { NSWorkspace.shared.open(TMDB.apiSettingsURL); return }
        guard r == .alertFirstButtonReturn else { return }
        TMDB.userToken = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        LibraryStore.shared.resetUnmatched()   // New token: try the unmatched items again
        library.model.rescan()
    }

    @MainActor @objc func showLibrary(_ sender: Any?) { library.showAndRefresh() }

    @MainActor @objc func showSettings(_ sender: Any?) { SettingsWindowController.shared.show() }
    /// Testing (--do testSettingsAudio@1): the Audio & Subtitles page, for screenshots
    @MainActor @objc func testSettingsAudio(_ sender: Any?) { SettingsWindowController.shared.show(page: 1) }
    @MainActor @objc func checkForUpdates(_ sender: Any?) { UpdateChecker.shared.check(manual: true) }

    @MainActor @objc func addLibraryFolder(_ sender: Any?) {
        library.showAndRefresh()
        library.model.addFolder()
    }

    // MARK: Menus

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        // App menu
        let app = NSMenu()
        app.addItem(item(String(localized: "关于 Luce"), #selector(showAbout(_:)), "", target: self))
        app.addItem(item(String(localized: "检查更新…"), #selector(checkForUpdates(_:)), "", target: self))
        app.addItem(.separator())
        app.addItem(item(String(localized: "设置…"), #selector(showSettings(_:)), ",", target: self))
        app.addItem(.separator())
        app.addItem(withTitle: String(localized: "隐藏 Luce"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: String(localized: "隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(.separator())
        app.addItem(withTitle: String(localized: "退出 Luce"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu: app, title: "Luce")

        // File
        let file = NSMenu(title: String(localized: "文件"))
        file.addItem(item(String(localized: "打开…"), #selector(openDocument(_:)), "o", target: self))
        let openNet = item(String(localized: "打开网络地址…"), #selector(openNetworkDocument(_:)), "o", target: self)
        openNet.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(openNet)
        file.addItem(item(String(localized: "添加文件夹到片库…"), #selector(addLibraryFolder(_:)), "", target: self))
        let recent = NSMenu(title: String(localized: "打开最近使用"))
        recent.addItem(withTitle: String(localized: "清除菜单"), action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: "")
        let recentItem = NSMenuItem(title: String(localized: "打开最近使用"), action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        file.addItem(recentItem)
        // The submenu with clearRecentDocuments: is filled with recent files by NSDocumentController
        file.addItem(.separator())
        // ⌘W closes the front window, as everywhere else; closing the player window stops playback (windowWillClose)
        file.addItem(withTitle: String(localized: "关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(submenu: file, title: String(localized: "文件"))

        // Playback
        let play = NSMenu(title: String(localized: "播放"))
        play.addItem(playerItem(String(localized: "播放"), #selector(PlayerWindowController.togglePause(_:)), " ", []))
        play.addItem(.separator())
        play.addItem(playerItem(String(localized: "前进 10 秒"), #selector(PlayerWindowController.seekForward(_:)), arrow(NSRightArrowFunctionKey), []))
        play.addItem(playerItem(String(localized: "后退 10 秒"), #selector(PlayerWindowController.seekBackward(_:)), arrow(NSLeftArrowFunctionKey), []))
        play.addItem(playerItem(String(localized: "前进 1 分钟"), #selector(PlayerWindowController.seekForwardLong(_:)), arrow(NSRightArrowFunctionKey), [.shift]))
        play.addItem(playerItem(String(localized: "后退 1 分钟"), #selector(PlayerWindowController.seekBackwardLong(_:)), arrow(NSLeftArrowFunctionKey), [.shift]))
        play.addItem(playerItem(String(localized: "从头播放"), #selector(PlayerWindowController.restartFromBeginning(_:)), "", []))
        play.addItem(.separator())
        play.addItem(playerItem(String(localized: "A-B 循环"), #selector(PlayerWindowController.cycleABLoop(_:)), "l", []))
        play.addItem(playerItem(String(localized: "逐帧前进"), #selector(PlayerWindowController.stepFrameForward(_:)), ".", []))
        play.addItem(playerItem(String(localized: "逐帧后退"), #selector(PlayerWindowController.stepFrameBackward(_:)), ",", []))
        play.addItem(.separator())
        play.addItem(playerItem(String(localized: "音量增大"), #selector(PlayerWindowController.volumeUp(_:)), arrow(NSUpArrowFunctionKey), []))
        play.addItem(playerItem(String(localized: "音量减小"), #selector(PlayerWindowController.volumeDown(_:)), arrow(NSDownArrowFunctionKey), []))
        play.addItem(.separator())
        play.addItem(playerItem(String(localized: "下一个文件"), #selector(PlayerWindowController.playNext(_:)), "n", []))
        play.addItem(playerItem(String(localized: "上一个文件"), #selector(PlayerWindowController.playPrevious(_:)), "p", []))
        play.addItem(.separator())
        play.addItem(dynamicSubmenu(String(localized: "章节"), id: "chapters"))
        play.addItem(playerItem(String(localized: "下一章"), #selector(PlayerWindowController.nextChapter(_:)), arrow(NSPageDownFunctionKey), []))
        play.addItem(playerItem(String(localized: "上一章"), #selector(PlayerWindowController.previousChapter(_:)), arrow(NSPageUpFunctionKey), []))
        play.addItem(.separator())
        play.addItem(dynamicSubmenu(String(localized: "速度"), id: "speed"))
        play.addItem(playerItem(String(localized: "加快"), #selector(PlayerWindowController.speedUp(_:)), "]", []))
        play.addItem(playerItem(String(localized: "减慢"), #selector(PlayerWindowController.speedDown(_:)), "[", []))
        play.addItem(playerItem(String(localized: "正常速度"), #selector(PlayerWindowController.speedReset(_:)), "\\", []))
        main.addItem(submenu: play, title: String(localized: "播放"))

        // Audio and subtitles
        let av = NSMenu(title: String(localized: "音频和字幕"))
        av.addItem(dynamicSubmenu(String(localized: "音轨"), id: "audio"))
        av.addItem(playerItem(String(localized: "切换音轨"), #selector(PlayerWindowController.cycleAudio(_:)), "a", []))
        av.addItem(dynamicSubmenu(String(localized: "声音输出"), id: "output"))
        av.addItem(playerItem(String(localized: "音频延迟 +0.05 秒"), #selector(PlayerWindowController.audioDelayUp(_:)), "=", []))
        av.addItem(playerItem(String(localized: "音频延迟 −0.05 秒"), #selector(PlayerWindowController.audioDelayDown(_:)), "-", []))
        av.addItem(.separator())
        av.addItem(dynamicSubmenu(String(localized: "字幕"), id: "subtitles"))
        av.addItem(playerItem(String(localized: "切换字幕"), #selector(PlayerWindowController.cycleSubtitle(_:)), "s", []))
        av.addItem(dynamicSubmenu(String(localized: "第二字幕"), id: "subtitles2"))
        av.addItem(playerItem(String(localized: "切换第二字幕"), #selector(PlayerWindowController.cycleSecondSubtitle(_:)), "s", [.shift]))
        av.addItem(playerItem(String(localized: "加载字幕文件…"), #selector(PlayerWindowController.loadSubtitleFile(_:)), "", []))
        av.addItem(playerItem(String(localized: "字幕延迟 +0.1 秒"), #selector(PlayerWindowController.subDelayUp(_:)), "x", []))
        av.addItem(playerItem(String(localized: "字幕延迟 −0.1 秒"), #selector(PlayerWindowController.subDelayDown(_:)), "z", []))
        av.addItem(.separator())
        av.addItem(playerItem(String(localized: "字幕变大"), #selector(PlayerWindowController.subtitleBigger(_:)), "=", [.option]))
        av.addItem(playerItem(String(localized: "字幕变小"), #selector(PlayerWindowController.subtitleSmaller(_:)), "-", [.option]))
        av.addItem(playerItem(String(localized: "字幕上移"), #selector(PlayerWindowController.subtitleUp(_:)), arrow(NSUpArrowFunctionKey), [.option]))
        av.addItem(playerItem(String(localized: "字幕下移"), #selector(PlayerWindowController.subtitleDown(_:)), arrow(NSDownArrowFunctionKey), [.option]))
        av.addItem(playerItem(String(localized: "重置字幕大小和位置"), #selector(PlayerWindowController.subtitleResetStyle(_:)), "0", [.option]))
        av.addItem(.separator())
        av.addItem(playerItem(String(localized: "重置延迟"), #selector(PlayerWindowController.resetDelays(_:)), "", []))
        main.addItem(submenu: av, title: String(localized: "音频和字幕"))

        // View
        let view = NSMenu(title: String(localized: "显示"))
        let fs = view.addItem(withTitle: String(localized: "进入全屏幕"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        view.addItem(playerItem(String(localized: "视频信息"), #selector(PlayerWindowController.toggleInfo(_:)), "i", []))
        view.addItem(playerItem(String(localized: "快捷设置"), #selector(PlayerWindowController.toggleQuickSettings(_:)), "c", []))
        view.addItem(.separator())
        view.addItem(dynamicSubmenu(String(localized: "画面比例"), id: "aspect"))
        view.addItem(playerItem(String(localized: "切换画面比例"), #selector(PlayerWindowController.cycleAspect(_:)), "r", []))
        view.addItem(.separator())
        view.addItem(playerItem(String(localized: "截图"), #selector(PlayerWindowController.takeScreenshot(_:)), "s", [.command, .shift]))
        view.addItem(playerItem(String(localized: "截图到剪贴板"), #selector(PlayerWindowController.copyScreenshot(_:)), "s", [.command, .shift, .control]))
        view.addItem(.separator())
        view.addItem(playerItem(String(localized: "画中画"), #selector(PlayerWindowController.togglePiP(_:)), "p", [.command, .option]))
        view.addItem(playerItem(String(localized: "窗口置顶"), #selector(PlayerWindowController.toggleFloatOnTop(_:)), "t", [.command, .option]))
        main.addItem(submenu: view, title: String(localized: "显示"))

        // Window
        let win = NSMenu(title: String(localized: "窗口"))
        win.addItem(withTitle: String(localized: "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: String(localized: "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(.separator())
        win.addItem(item(String(localized: "片库"), #selector(showLibrary(_:)), "l", target: self))
        main.addItem(submenu: win, title: String(localized: "窗口"))
        NSApp.windowsMenu = win

        // Help
        let help = NSMenu(title: String(localized: "帮助"))
        help.addItem(item(String(localized: "复制诊断信息"), #selector(copyDiagnostics(_:)), "", target: self))
        help.addItem(item(String(localized: "报告问题…"), #selector(reportIssue(_:)), "", target: self))
        help.addItem(.separator())
        help.addItem(item(String(localized: "Luce 网站"), #selector(openWebsite(_:)), "", target: self))
        main.addItem(submenu: help, title: String(localized: "帮助"))
        NSApp.helpMenu = help
        return main
    }

    /// Submenus built when opened (audio tracks/subtitles/chapters/speed…). Told apart by identifier, since titles change with the language
    private func dynamicSubmenu(_ title: String, id: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.submenu = NSMenu(title: title)
        it.submenu?.identifier = NSUserInterfaceItemIdentifier(id)
        it.submenu?.delegate = self
        return it
    }

    private func item(_ title: String, _ action: Selector, _ key: String, target: AnyObject?) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = target
        return it
    }

    /// Playback menu items, targeting the current player window. Shortcuts without modifiers (space, arrows, letters)
    /// work only while a player window is in front, so they do not interfere with typing in open dialogs
    private func playerItem(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.keyEquivalentModifierMask = mods
        it.target = PlayerTarget.shared
        return it
    }

    private func arrow(_ k: Int) -> String { String(Character(UnicodeScalar(UInt16(k))!)) }
}

/// Forwarding target for menu items: the current player window
final class PlayerTarget: NSObject, NSMenuItemValidation {
    static let shared = PlayerTarget()
    weak var player: PlayerWindowController?

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (player?.responds(to: aSelector) ?? false)
    }
    override func forwardingTarget(for aSelector: Selector!) -> Any? { player }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let player, NSApp.keyWindow === player.window else { return false }
        return player.validateMenuItem(item)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let p = player else { return }
        let src: NSMenu
        switch menu.identifier?.rawValue {
        case "audio": src = p.makeAudioMenu()
        case "subtitles": src = p.makeSubtitleMenu()
        case "subtitles2":
            src = p.makeSecondSubtitleMenu()
            menu.autoenablesItems = false   // greyed-out entries (the main subtitle, bitmap subtitles) stay greyed out
        case "chapters": src = p.makeChapterMenu()
        case "aspect": src = p.extras.makeAspectMenu()
        case "output": src = p.extras.makeDeviceMenu()
        case "speed": src = p.makeSpeedMenu()
        default: return
        }
        menu.removeAllItems()
        for it in src.items {
            src.removeItem(it)
            menu.addItem(it)
        }
    }
}

extension NSMenu {
    /// Adds a top-level menu item with a submenu
    func addItem(submenu: NSMenu, title: String) {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        submenu.title = title
        it.submenu = submenu
        addItem(it)
    }
}
