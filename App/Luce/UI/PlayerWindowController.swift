// Player window: owns the current file's demuxer and playback engine; handles open/close, resume, track selection, external subtitles,
// playing on through the folder, chapters, playback speed, audio/subtitle delay, full screen, keyboard.

import AppKit
import AVFoundation

final class PlayerWindowController: NSWindowController, NSWindowDelegate, PlayerViewDelegate, NSMenuItemValidation {
    let playerView: PlayerView
    /// Aspect ratio, Picture in Picture, audio output device, float on top (see PlayerExtras.swift)
    lazy var extras = PlayerExtras(self)
    private lazy var quickSettings = QuickSettings(self)
    lazy var nowPlaying = NowPlaying(self)
    private lazy var skipController = SkipController(self)
    private(set) var engine: PlaybackEngine?
    private(set) var demuxer: Demuxer?
    private(set) var url: URL?
    private var subEvents: [SubEvent] = []
    private var shownSubsKey = ""
    private var uiTimer: Timer?
    private var subTimer: Timer?
    private var saveTimer: Timer?

    // External subtitles
    private var externalSubs: [ExternalSubtitle] = []
    private var ass: AssRenderer?          // ASS styled subtitles (used for embedded or external .ass)
    private var subStyle = SubtitleStyle.current   // Subtitle style last used (redraw only when settings change)
    private var activeExternal: Int?
    private static let externalTag = 100_000

    // Second subtitle: a text subtitle shown above the main one, with its own style and delay. Saved per show / movie.
    private enum SecondSource: Equatable { case stream(Int32), external(Int) }
    private var second: SecondSource?
    private(set) var subDelay2: Double = 0
    private var subStyle2 = SubtitleStyle.second
    private var placement2 = SubtitleStyle.secondPlacement
    private var shownSecondKey = ""
    private var shownAss: [SubEvent] = []   // the last ASS image, redrawn when only the second subtitle changes
    /// Called after the main or second subtitle choice changes (the quick settings page rebuilds itself)
    var onSubtitleChoiceChanged: (() -> Void)?
    /// Library scope key for subtitle persistence (show key for episodes, item path for remote movies)
    var librarySubtitleScope: ((URL) -> String?)?
    private var currentTrackScope: String?
    private var currentSubFileKey: String?
    private var restoredTrackPref: SubtitleStore.TrackPref?
    private var userChangedPrimarySub = false
    private var userChangedSecondSub = false
    private var shouldPersistSubtitles: Bool { !isScriptedRun || UserDefaults.standard.bool(forKey: "persistSubtitlesInTest") }

    // Settings kept across files
    private var volume: Float = 1
    private var scrubPreview: ScrubPreview?
    private(set) var speed: Float = 1
    static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    // Per-file settings
    private(set) var subDelay: Double = 0

    // Opening (network opens take seconds and run in the background)
    private var openToken = 0              // Incremented on every open/close; invalidates opens not yet finished
    private var opening: IOInterrupt?      // Network connection being opened, cancelled on close
    /// Called after every successful open (for command-line tests)
    var onOpened: (() -> Void)?
    /// Scripted runs: the file could not be opened (an alert is up)
    var onOpenFailed: (() -> Void)?

    // Network status
    private var rateSamples: [(t: CFAbsoluteTime, bytes: Int64)] = []
    private var downloadRate = 0.0         // Bytes/second
    private var bufferingSince: CFAbsoluteTime?
    private var lastProgress: (t: CFAbsoluteTime, bytes: Int64) = (0, -1)   // Last time new data arrived
    private var shownError: String?

    // Folder playlist
    private var playlist: [URL] = []
    private var openingURL: URL?
    private var activeURL: URL? { url ?? openingURL }
    private var trackNav = TrackNav()
    private var advancing = false
    /// Auto-advance: the files after the one being opened, tried in turn when it can't be played (no alert in between)
    private var advanceRest: [URL] = []
    /// The file being opened was chosen by auto-advance, not by the user
    private var openingAutomatically = false
    static let videoExtensions = MediaFiles.video
    static let audioExtensions = MediaFiles.audio

    init() {
        playerView = PlayerView(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        let w = NSWindow(contentRect: playerView.frame,
                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = .black
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = playerView
        w.minSize = NSSize(width: 480, height: 270)
        w.center()
        w.setFrameAutosaveName("PlayerWindow")
        w.isReleasedWhenClosed = false   // the controller keeps it; ⌘W and the close button only hide it
        super.init(window: w)
        w.delegate = self
        playerView.delegate = self
        playerView.onControlsVisibilityChanged = { [weak self] in self?.skipController.refresh() }
        playerView.infoCopyButton.target = self
        playerView.infoCopyButton.action = #selector(copyDiagnostics(_:))
        // Lid closed / sleep: pause (as AVPlayer does); do not resume automatically on wake
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let e = self.engine, e.playing else { return }
            e.setPlaying(false)
            self.tick()
        }
        // Subtitle style changed in Settings: redraw the current subtitle at once
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let st = SubtitleStyle.current, st2 = SubtitleStyle.second, p2 = SubtitleStyle.secondPlacement
                guard st != self.subStyle || st2 != self.subStyle2 || p2 != self.placement2 else { return }
                self.subStyle = st
                self.subStyle2 = st2
                self.placement2 = p2
                self.refreshSubtitles(force: true)
            }
        }
        // Library changed (e.g. scan finished while playing): refresh prev/next buttons
        NotificationCenter.default.addObserver(forName: LibraryStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeURL != nil else { return }
                self.updateTrackNavigation()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Open / close

    /// Reopens the current file at the current position, e.g. after the hardware decoding setting changed
    @objc func reopenCurrent(_ sender: Any? = nil) { reopen(keepPause: true) }

    /// What the viewer chose for the open file, carried over when the same file is reopened (system decoder
    /// fallback, decoding setting changed, network reconnect): tracks, subtitle files, delays, pause, aspect
    private struct Carry {
        let url: URL
        let audio: Int32?
        let subtitle: Int32?
        let externals: [ExternalSubtitle]
        let activeExternal: Int?
        let second: SecondSource?
        let subDelay: Double, subDelay2: Double, audioDelay: Double
        let paused: Bool
        let aspect: AspectMode
    }
    private var carry: Carry?

    /// Reopens the current file at `t` (default: the current position) and restores the viewer's choices once it is open
    @discardableResult
    private func reopen(at t: Double? = nil, softwareVideo: Bool = false, keepPause: Bool = false) -> Bool {
        guard let u = url, let e = engine, let d = demuxer else { return false }
        let sel = d.selection
        let c = Carry(url: u, audio: sel.audioIndex, subtitle: sel.subtitleIndex, externals: externalSubs,
                      activeExternal: activeExternal, second: second, subDelay: subDelay, subDelay2: subDelay2,
                      audioDelay: e.audioDelay, paused: keepPause && !e.playing, aspect: playerView.aspectMode)
        open(u, startAt: t ?? e.currentTime, softwareVideo: softwareVideo)
        carry = c   // after open(): a fresh open clears it
        return true
    }

    /// softwareVideo: decode video with FFmpeg even if the system could (used after the system decoder failed on this file)
    func open(_ url: URL, startAt: Double? = nil, softwareVideo: Bool = false) {
        open(url, startAt: startAt, softwareVideo: softwareVideo, automatically: false)
    }

    private func open(_ url: URL, startAt: Double? = nil, softwareVideo: Bool = false, automatically: Bool) {
        openingAutomatically = automatically
        if !automatically { advanceRest = [] }
        // A subtitle file was dropped/opened: add it to the current video
        if url.isFileURL && ExternalSubtitle.extensions.contains(url.pathExtension.lowercased()) {
            addExternalSubtitle(url, select: true)
            return
        }
        carry = nil
        if NetSource.needsMount(url) { mountAndOpen(url); return }
        let previousPlaylist = playlist
        closeMedia()
        openingURL = url
        if url.isFileURL && previousPlaylist.contains(where: { $0.path == url.path }) {
            playlist = previousPlaylist
        }
        let token = openToken
        let intr = IOInterrupt()
        opening = intr
        window?.title = NetSource.title(url)
        playerView.title = NetSource.title(url)
        updateTrackNavigation()
        skipController.willOpen(url: url)
        showWindow(nil)
        if !url.isFileURL { playerView.setBusy(String(localized: "正在连接 \(url.host ?? "")…")) }
        else {   // Local files usually open instantly; shown only when slow (e.g. network disks)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                if let self, self.openToken == token, self.opening != nil { self.playerView.setBusy(String(localized: "正在打开…")) }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Demuxer(url: url, interrupt: intr, softwareVideo: softwareVideo) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openToken == token else { return }   // Closed or something else opened meanwhile
                self.opening = nil
                self.playerView.setBusy(nil)
                switch r {
                case .success(let d): self.didOpen(url, d, startAt: startAt)
                case .failure(DemuxError.cancelled): break
                case .failure(let e) where self.openingAutomatically:
                    self.openingURL = nil
                    self.playlist = []
                    self.updateTrackNavigation()
                    self.skipUnplayable(url, "\(e)")
                case .failure(let e):
                    self.openingURL = nil
                    self.playlist = []
                    self.updateTrackNavigation()
                    self.showOpenError(url, "\(e)")
                }
            }
        }
    }

    /// For Copy Diagnostics: the failure without the file name
    private func logOpenFailure(_ url: URL, _ text: String) {
        var anonymous = text
        for n in [NetSource.title(url), url.lastPathComponent] where !n.isEmpty {
            anonymous = anonymous.replacingOccurrences(of: n, with: "<file>")
        }
        let ext = url.pathExtension.isEmpty ? "" : " (.\(url.pathExtension.lowercased()))"
        logEvent("open failed\(ext): " + anonymous.replacingOccurrences(of: "\n", with: " · "))
    }

    /// Auto-advance reached a file that can't be played (a broken download, a DVD or installer image in the folder):
    /// say so briefly and go on with the next one, instead of stopping the evening with an alert
    private func skipUnplayable(_ url: URL, _ text: String) {
        logOpenFailure(url, text)
        print("[advance] skipped unplayable file"); fflush(stdout)
        window?.title = "Luce"
        if let next = advanceRest.first {
            advanceRest.removeFirst()
            playerView.showToast(String(localized: "已跳过无法播放的“\(NetSource.title(url))”"), seconds: 4)
            open(next, automatically: true)
        } else {
            playerView.showToast(String(localized: "“\(NetSource.title(url))”无法播放, 自动播放已停止"), seconds: 5)
        }
    }

    private func showOpenError(_ url: URL, _ text: String) {
        window?.title = "Luce"
        logOpenFailure(url, text)
        onOpenFailed?()
        let a = NSAlert()
        a.messageText = String(localized: "无法播放“\(NetSource.title(url))”")
        a.informativeText = DemuxError.reason(text, url)
        a.alertStyle = .warning
        a.addButton(withTitle: String(localized: "确定"))
        a.addButton(withTitle: String(localized: "复制诊断信息"))
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            if r == .alertSecondButtonReturn { self?.copyDiagnostics(nil) }
        }
        if let w = window { showWindow(nil); a.beginSheetModal(for: w, completionHandler: done) } else { done(a.runModal()) }
    }

    /// smb:// etc.: mount the share first (the system shows a login dialog when needed), then open as a local file; a folder brings up a file picker
    private func mountAndOpen(_ url: URL) {
        closeMedia()
        let token = openToken
        showWindow(nil)
        playerView.setBusy(String(localized: "正在连接 \(url.host ?? "")…"))
        NetSource.mount(url) { [weak self] r in
            guard let self, self.openToken == token else { return }
            self.playerView.setBusy(nil)
            switch r {
            case .failure(.cancelled): break
            // The system (NetAuth) has already shown an error/login dialog; only a short message on the picture here, no second dialog
            case .failure(let e): self.playerView.showToast("无法连接 \(url.host ?? ""): \(e)", seconds: 6)
            case .success(let local):
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir) else {
                    self.showOpenError(url, String(localized: "共享已连接, 但找不到这个文件:\n\(local.path)")); return
                }
                if !isDir.boolValue { self.open(local); return }
                let p = NSOpenPanel()
                p.directoryURL = local
                p.canChooseDirectories = false
                p.message = String(localized: "选择要播放的视频")
                if let w = self.window {
                    p.beginSheetModal(for: w) { [weak self] r in if r == .OK, let u = p.url { self?.open(u) } }
                }
            }
        }
    }

    private func didOpen(_ url: URL, _ d: Demuxer, startAt explicitStart: Double? = nil) {
        advanceRest = []
        openingURL = nil
        self.url = url
        demuxer = d
        let i = d.info
        // Reopening the same file: restore the track choices before the engine starts reading
        let carried = carry?.url == url ? carry : nil
        carry = nil
        if let c = carried {
            if c.audio != d.selection.audioIndex { d.selectAudio(c.audio ?? -1) }
            let sub = c.activeExternal == nil ? c.subtitle : nil
            if sub != d.selection.subtitleIndex { d.selectSubtitle(sub ?? -1) }
            if case .stream(let k) = c.second { d.selectSecondSubtitle(k) }
        }
        // Audio-only: no picture size, so the cover is shown in a 16:9 window
        let frameSize = d.audioOnly ? CGSize(width: 720, height: 405) : i.displaySize
        playerView.videoSize = frameSize
        playerView.displaySize = d.audioOnly ? nil : i.displaySize   // Non-square pixels / rotation
        playerView.rotation = d.audioOnly ? 0 : i.rotation
        playerView.setArtwork(d.coverArt, title: NetSource.title(url), show: d.audioOnly)
        let layer = playerView.resetVideoLayer()
        let e = PlaybackEngine(demuxer: d, videoRenderer: layer.sampleBufferRenderer)
        e.onSubtitle = { [weak self] ev in self?.addSubtitle(ev) }
        e.onSubtitleReset = { [weak self] in
            self?.subEvents.removeAll()
            self?.refreshSubtitles(force: true)
        }
        engine = e
        e.onAudioShort = { [weak self] text in self?.logEvent(text) }
        e.onAudioRefed = { [weak self] t in
            self?.logEvent(String(format: "audio output flushed by the system at %.1f s; audio handed over again, picture untouched", t))
        }
        e.onRecover = { [weak self] reason, gaveUp in
            guard let self else { return }
            self.logEvent((gaveUp ? "playback error, paused: " : "recovered from: ") + reason)
            if gaveUp {
                self.playerView.showToast(String(localized: "播放出错, 已暂停: \(reason)"), seconds: 5)
                self.tick()
            }
        }
        // The system decoder cannot take this stream: reopen at the same position with software decoding
        e.onSystemDecoderFailed = { [weak self] reason in
            guard let self, self.url != nil else { return }
            print("[fallback] system decoder failed (\(reason)); reopening with software decoding"); fflush(stdout)
            self.logEvent("system decoder failed (\(reason)); reopened with software decoding")
            self.reopen(softwareVideo: true)
            self.playerView.showToast(String(localized: "系统解码失败, 已改用软件解码"), seconds: 4)
        }
        e.volume = volume
        extras.didOpen()
        // Scrub bar preview pictures: seekable local video files
        if url.isFileURL, !d.audioOnly, e.canSeek {
            let preview = ScrubPreview(url: url, duration: e.duration, rotation: i.rotation)
            scrubPreview = preview
            playerView.previewSource = { [weak preview] t, done in preview?.image(at: t, done) }
        }

        // External subtitles: same-name subtitles next to the video load automatically and are usually preferred;
        // saved choices for this show / movie take priority over defaults, and delays restore per file.
        if let c = carried {
            externalSubs = c.externals
            activeExternal = c.activeExternal
            second = c.second
            subDelay = c.subDelay
            subDelay2 = c.subDelay2
        } else {
            userChangedPrimarySub = false
            userChangedSecondSub = false
            let remotePath = RemotePlayback.shared.libraryPath(for: url)
            let scope = SubtitleStore.trackScopeKey(for: url, libraryScope: librarySubtitleScope?(url))
            let fKey = SubtitleStore.fileKey(for: url, remotePath: remotePath)
            currentTrackScope = scope
            currentSubFileKey = fKey
            let sameFile = scope == fKey
            let saved = SubtitleStore.loadTrackPref(scope: scope)
            restoredTrackPref = saved

            if url.isFileURL { for u in ExternalSubtitle.candidates(for: url) { addExternalSubtitle(u, select: false) } }
            if sameFile, let saved {
                for spec in [saved.primary, saved.second] {
                    if case .external(_, _, _, _, let fp?) = spec,
                       FileManager.default.fileExists(atPath: fp),
                       !externalSubs.contains(where: { $0.url.path == fp }) {
                        addExternalSubtitle(URL(fileURLWithPath: fp), select: false)
                    }
                }
            }

            let emb = embeddedCandidates(from: d)
            let ext = externalCandidates()
            var appliedPrimary = false
            if let prim = saved?.primary,
               let match = prim.match(embedded: emb, externals: ext, isSecond: false, sameFile: sameFile) {
                switch match {
                case .off: d.selectSubtitle(-1); activeExternal = nil; appliedPrimary = true
                case .embedded(let idx): d.selectSubtitle(idx); activeExternal = nil; appliedPrimary = true
                case .external(let k): d.selectSubtitle(-1); activeExternal = k; appliedPrimary = true
                }
            }
            if !appliedPrimary, let k = TrackLanguage.pickExternal(externalSubs.map(\.url), embedded: d.subtitleTracks) {
                d.selectSubtitle(-1)
                activeExternal = k
            }
            if let sec = saved?.second, sec != .off,
               let match = sec.match(embedded: emb, externals: ext, isSecond: true, sameFile: sameFile,
                                     excludeEmbedded: activeExternal == nil ? d.selection.subtitleIndex : nil,
                                     excludeExternal: activeExternal) {
                switch match {
                case .embedded(let idx): d.selectSecondSubtitle(idx); second = .stream(idx)
                case .external(let k): second = .external(k)
                case .off: break
                }
            }
            if let savedDelay = SubtitleStore.loadDelayPref(fileKey: fKey) {
                subDelay = savedDelay.delay1
                subDelay2 = savedDelay.delay2
            }
        }
        playlist = url.isFileURL && d.disc == nil ? Self.folderPlaylist(for: url) : []   // a disc folder has no folder playlist
        updateTrackNavigation()
        // Jellyfin / Emby: subtitle files stored next to the video on the server. They arrive after playback has
        // started; restore a saved external choice if still untouched, otherwise apply the default pick.
        if RemotePlayback.shared.isRemote(url) {
            let openedSub = d.selection.subtitleIndex
            Task { [weak self] in
                let files = await RemotePlayback.shared.externalSubtitles(for: url)
                await MainActor.run {
                    guard let self, !files.isEmpty, self.url == url, self.demuxer === d else { return }
                    let before = self.externalSubs.count
                    for (f, name) in files { self.addExternalSubtitle(f, select: false, name: name) }
                    let added = Array(self.externalSubs[before...])
                    guard carried == nil, !added.isEmpty else { return }
                    let emb = self.embeddedCandidates(from: d)
                    let ext = self.externalCandidates()
                    if !self.userChangedPrimarySub {
                        if case .external = self.restoredTrackPref?.primary,
                           let match = self.restoredTrackPref?.primary?.match(embedded: emb, externals: ext, isSecond: false, sameFile: self.currentTrackScope == self.currentSubFileKey),
                           case .external(let k) = match {
                            self.selectExternal(k, persist: false)
                        } else if self.restoredTrackPref?.primary == nil, self.activeExternal == nil, d.selection.subtitleIndex == openedSub,
                                  let k = TrackLanguage.pickExternal(added.map(\.url), embedded: d.subtitleTracks) {
                            self.selectExternal(before + k, persist: false)
                        }
                    }
                    if !self.userChangedSecondSub,
                       case .external = self.restoredTrackPref?.second,
                       let match = self.restoredTrackPref?.second?.match(embedded: emb, externals: ext, isSecond: true,
                                                                           sameFile: self.currentTrackScope == self.currentSubFileKey,
                                                                           excludeEmbedded: self.activeExternal == nil ? d.selection.subtitleIndex : nil,
                                                                           excludeExternal: self.activeExternal),
                       case .external(let k) = match {
                        self.selectSecond(.external(k), persist: false)
                    }
                }
            }
        }

        window?.title = NetSource.title(url)
        playerView.title = NetSource.title(url)
        playerView.chapterMarks = d.chapters.map { ($0.start, $0.title) }
        playerView.setVolume(volume)
        playerView.pipAvailable = !d.audioOnly
        window?.representedURL = url.isFileURL ? url : nil
        if isScriptedRun {}   // test scripts leave no trace in Recent
        else if url.isFileURL { NSDocumentController.shared.noteNewRecentDocumentURL(url) } else { URLHistory.add(url) }
        if carried == nil { fitWindow(to: frameSize) }   // a reopen keeps the window as the viewer left it
        playerView.hasMedia = true
        nowPlaying.didOpen(url: url, demuxer: d)
        skipController.didOpen(url: url, demuxer: d, duration: e.duration, audioOnly: d.audioOnly, canSeek: e.canSeek)

        var startAt = 0.0
        if let t = explicitStart, e.canSeek {
            startAt = t
        } else if e.canSeek, Prefs.resumePlayback, let t = ResumeStore.position(for: url), t < i.duration - 5 {
            startAt = t
            playerView.showToast(String(localized: "从上次的位置 \(formatTime(t)) 继续播放"))
        }
        e.start(at: startAt)
        if speed != 1 { e.setRate(speed) }
        if let c = carried {
            if c.audioDelay != 0 { e.setAudioDelay(c.audioDelay) }
            if c.paused { e.togglePause() }
            playerView.aspectMode = c.aspect
            onSubtitleChoiceChanged?()
        }
        if let k = activeExternal, startAt == 0 { playerView.showToast(String(localized: "字幕: \(externalSubs[k].name)")) }

        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        subTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.refreshSubtitles() }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.savePosition() }
        showWindow(nil)
        window?.makeFirstResponder(playerView)
        onOpened?()
    }

    func closeMedia() {
        openToken += 1
        opening?.abort = true
        opening = nil
        playerView.setBusy(nil)
        rateSamples.removeAll()
        lastProgress = (0, -1)
        downloadRate = 0
        bufferingSince = nil
        shownError = nil
        savePosition()
        uiTimer?.invalidate(); subTimer?.invalidate(); saveTimer?.invalidate()
        engine?.stop()
        engine = nil
        demuxer = nil
        playerView.previewSource = nil
        scrubPreview?.close()
        scrubPreview = nil
        url = nil
        openingURL = nil
        playlist = []
        trackNav = TrackNav()
        playerView.setTrackNavigation(previous: nil, next: nil)
        subEvents.removeAll()
        externalSubs.removeAll()
        activeExternal = nil
        second = nil
        subDelay2 = 0
        shownAss = []
        shownSecondKey = ""
        ass = nil
        subDelay = 0
        currentTrackScope = nil
        currentSubFileKey = nil
        restoredTrackPref = nil
        userChangedPrimarySub = false
        userChangedSecondSub = false
        advancing = false
        playerView.showSubtitles([])
        extras.didClose()
        nowPlaying.didClose()
        skipController.didClose()
        playerView.hasMedia = false
        playerView.setArtwork(nil, title: "", show: false)
        playerView.infoLabel.stringValue = ""
        playerView.needsLayout = true
        playerView.title = ""
        playerView.chapterMarks = []
        window?.title = "Luce"
        window?.representedURL = nil
    }

    func savePosition() {
        guard let engine, let url, engine.canSeek else { return }
        ResumeStore.save(engine.currentTime, duration: engine.duration, for: url)
    }

    /// Resizes the window to the video's ratio: at most 80% of the screen's usable area
    func fitWindow(to size: CGSize) {
        guard let w = window, !w.styleMask.contains(.fullScreen), size.width > 0, size.height > 0,
              let screen = w.screen ?? NSScreen.main else { return }
        w.contentAspectRatio = size
        let vf = screen.visibleFrame
        let scale = min(vf.width * 0.8 / size.width, vf.height * 0.8 / size.height, 1)
        var cw = size.width * scale, ch = size.height * scale
        if cw < 640 { ch *= 640 / cw; cw = 640 }
        let frame = w.frameRect(forContentRect: CGRect(x: 0, y: 0, width: cw, height: ch))
        let origin = CGPoint(x: vf.midX - frame.width / 2, y: vf.midY - frame.height / 2)
        w.setFrame(CGRect(origin: origin, size: frame.size), display: true, animate: w.isVisible)
    }

    func windowWillClose(_ notification: Notification) { closeMedia() }

    // MARK: Playback controls

    /// Reconnecting after the network gave up: reopen the same address and continue from t (the old demuxer may be in an error state and is not reused)
    private func reconnectIfFailed(at t: Double? = nil) -> Bool {
        guard let engine, engine.stats.error != nil else { return false }
        reopen(at: t ?? engine.currentTime)
        playerView.showToast(String(localized: "重新连接…"))
        return true
    }

    @objc func togglePause(_ sender: Any? = nil) {
        guard let engine else { return }
        if reconnectIfFailed() { return }
        if !engine.playing && engine.isAtEnd { engine.seek(to: 0) }
        engine.togglePause()
        tick()
    }

    func seek(by delta: Double) {
        guard let engine else { return }
        if reconnectIfFailed(at: max(0, engine.currentTime + delta)) { return }
        engine.seek(to: engine.currentTime + delta)
        playerView.showControls()
    }

    @objc func seekForward(_ sender: Any?) { seek(by: Prefs.skipSeconds) }
    @objc func seekBackward(_ sender: Any?) { seek(by: -Prefs.skipSeconds) }
    @objc func seekForwardLong(_ sender: Any?) { seek(by: 60) }
    @objc func seekBackwardLong(_ sender: Any?) { seek(by: -60) }
    @objc func restartFromBeginning(_ sender: Any?) { engine?.seek(to: 0) }

    // MARK: Playlist (library show order / same folder)

    static func folderPlaylist(for url: URL) -> [URL] { MediaFiles.folderPlaylist(for: url) }

    private var playlistIndex: Int? { activeURL.flatMap { u in playlist.firstIndex { $0.path == u.path } } }
    /// Read-only previous / next episode lookup from the library (never mutates RemotePlayback)
    var libraryNavigation: ((URL) -> PlaylistNavigation.LibraryState)?
    /// Resolves a library item ID when actually opening it (registers RemotePlayback for server items)
    var libraryOpenTarget: ((Int) -> (url: URL, startAt: Double?, title: String)?)?
    /// Upcoming local episode URLs in the same show (used by auto-advance to skip unplayable files)
    var libraryUpcomingURLs: ((Int) -> [URL])?
    /// Read-only TMDB metadata for the current file (used by SkipController for TheIntroDB fallback)
    var libraryMetadata: ((URL) -> (tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool)?)?
    var libraryMetadataByID: ((Int) -> (tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool)?)?
    var hasNextTrack: Bool { trackNav.hasNext }
    func nextTrackMetadata() -> (tmdbID: Int, season: Int?, episode: Int?, isMovie: Bool)? {
        switch trackNav.next {
        case .file(let u): return libraryMetadata?(u)
        case .library(let id, _): return libraryMetadataByID?(id)
        case nil: return nil
        }
    }
    func refreshSkipSegmentsUI() { skipController.refresh() }

    private func updateTrackNavigation() {
        let current = activeURL
        let lib = current.flatMap { libraryNavigation?($0) } ?? .notLibraryEpisode
        let isDisc = demuxer?.disc != nil || (current?.isFileURL == true && BluRay.isDiscRoot(current!.path))
        trackNav = PlaylistNavigation.resolve(currentURL: current, isDisc: isDisc, folderPlaylist: playlist, library: lib)
        playerView.setTrackNavigation(previous: trackNav.previousTitle, next: trackNav.nextTitle, isEpisode: trackNav.isEpisode)
    }

    private func navigate(to target: TrackNav.Target?, isNext: Bool) {
        guard let target else {
            let msg: String
            if trackNav.isEpisode {
                msg = isNext ? String(localized: "已经是最后一集") : String(localized: "已经是第一集")
            } else if activeURL?.isFileURL == true && demuxer?.disc == nil && !playlist.isEmpty {
                msg = isNext ? String(localized: "已经是文件夹里的最后一个") : String(localized: "已经是文件夹里的第一个")
            } else {
                msg = isNext ? String(localized: "没有下一个") : String(localized: "没有上一个")
            }
            playerView.showToast(msg)
            return
        }
        switch target {
        case .file(let u):
            open(u)
            playerView.showToast(isNext ? String(localized: "下一个: \(NetSource.title(u))") : String(localized: "上一个: \(NetSource.title(u))"))
        case .library(let id, _):
            guard let resolved = libraryOpenTarget?(id) else { return }
            open(resolved.url, startAt: resolved.startAt)
            playerView.showToast(isNext ? String(localized: "下一个: \(resolved.title)") : String(localized: "上一个: \(resolved.title)"))
        }
    }

    @objc func playNext(_ sender: Any?) { navigate(to: trackNav.next, isNext: true) }

    @objc func playPrevious(_ sender: Any?) { navigate(to: trackNav.previous, isNext: false) }

    // MARK: Chapters

    private var chapters: [Chapter] { demuxer?.chapters ?? [] }
    private var currentChapterIndex: Int? {
        guard let t = engine?.currentTime else { return nil }
        return chapters.lastIndex { $0.start <= t + 0.5 }
    }

    private func jump(toChapter k: Int) {
        guard chapters.indices.contains(k) else { return }
        engine?.seek(to: chapters[k].start)
        playerView.showToast("\(k + 1)/\(chapters.count)  \(chapters[k].title)")
    }

    @objc func nextChapter(_ sender: Any?) {
        guard let t = engine?.currentTime, let k = chapters.firstIndex(where: { $0.start > t + 1 }) else {
            playerView.showToast(chapters.isEmpty ? String(localized: "没有章节") : String(localized: "已经是最后一章")); return
        }
        jump(toChapter: k)
    }

    @objc func previousChapter(_ sender: Any?) {
        guard let t = engine?.currentTime, !chapters.isEmpty else { playerView.showToast(String(localized: "没有章节")); return }
        // "Previous chapter" within 3 seconds of a chapter's start goes to the previous chapter, otherwise to this chapter's start
        let k = chapters.lastIndex { $0.start < t - 3 } ?? 0
        jump(toChapter: k)
    }

    @objc private func chapterItemChosen(_ item: NSMenuItem) { jump(toChapter: item.tag) }

    func makeChapterMenu() -> NSMenu {
        let m = NSMenu()
        guard !chapters.isEmpty else { m.addItem(withTitle: String(localized: "没有章节"), action: nil, keyEquivalent: ""); return m }
        let cur = currentChapterIndex
        for (k, c) in chapters.enumerated() {
            let it = NSMenuItem(title: "\(k + 1). \(c.title)  (\(formatTime(c.start)))", action: #selector(chapterItemChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = k
            it.state = k == cur ? .on : .off
            m.addItem(it)
        }
        return m
    }

    // MARK: Speed

    func setSpeed(_ r: Float) {
        speed = r
        engine?.setRate(r)
        playerView.showToast(r == 1 ? String(localized: "正常速度") : String(localized: "速度 \(Self.speedLabel(r))"))
    }

    static func speedLabel(_ r: Float) -> String { String(format: r == r.rounded() ? "%.0f×" : "%g×", r) }

    @objc func speedUp(_ sender: Any?) {
        if let r = Self.speeds.first(where: { $0 > speed }) { setSpeed(r) }
    }
    @objc func speedDown(_ sender: Any?) {
        if let r = Self.speeds.last(where: { $0 < speed }) { setSpeed(r) }
    }
    @objc func speedReset(_ sender: Any?) { setSpeed(1) }
    @objc private func speedItemChosen(_ item: NSMenuItem) { setSpeed(Self.speeds[item.tag]) }

    @objc func cycleAspect(_ sender: Any?) { extras.cycleAspect() }
    @objc func togglePiP(_ sender: Any?) { extras.togglePiP() }
    @objc func toggleFloatOnTop(_ sender: Any?) { extras.toggleFloat() }
    @objc func cycleABLoop(_ sender: Any?) { extras.cycleLoop() }
    @objc func stepFrameForward(_ sender: Any?) { extras.stepFrame(1) }
    @objc func stepFrameBackward(_ sender: Any?) { extras.stepFrame(-1) }

    func makeSpeedMenu() -> NSMenu {
        let m = NSMenu()
        for (k, r) in Self.speeds.enumerated() {
            let it = NSMenuItem(title: r == 1 ? String(localized: "正常 (1×)") : Self.speedLabel(r), action: #selector(speedItemChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = k
            it.state = r == speed ? .on : .off
            m.addItem(it)
        }
        return m
    }

    // MARK: Delay

    @objc func audioDelayUp(_ sender: Any?) { changeAudioDelay(0.05) }
    @objc func audioDelayDown(_ sender: Any?) { changeAudioDelay(-0.05) }
    func changeAudioDelay(_ d: Double) {
        guard let engine, engine.audioRenderer != nil else { return }
        let v = ((engine.audioDelay + d) * 100).rounded() / 100
        engine.setAudioDelay(v)
        playerView.showToast(String(localized: "音频延迟 \(String(format: "%+.2f", v)) 秒") + (v > 0 ? String(localized: " (声音更晚)") : v < 0 ? String(localized: " (声音更早)") : ""))
    }

    @objc func subDelayUp(_ sender: Any?) { changeSubDelay(0.1) }
    @objc func subDelayDown(_ sender: Any?) { changeSubDelay(-0.1) }
    /// The main subtitle's delay (keys Z / X). With a second subtitle on, the toast says which one moved
    func changeSubDelay(_ d: Double) {
        subDelay = ((subDelay + d) * 10).rounded() / 10
        persistSubDelays()
        refreshSubtitles(force: true)
        let v = String(format: "%+.1f", subDelay)
        let head = second == nil ? String(localized: "字幕延迟 \(v) 秒") : String(localized: "主字幕延迟 \(v) 秒")
        playerView.showToast(head + Self.delayHint(subDelay))
    }

    func changeSubDelay2(_ d: Double) {
        subDelay2 = ((subDelay2 + d) * 10).rounded() / 10
        persistSubDelays()
        refreshSubtitles(force: true)
        playerView.showToast(String(localized: "第二字幕延迟 \(String(format: "%+.1f", subDelay2)) 秒") + Self.delayHint(subDelay2))
    }

    private static func delayHint(_ v: Double) -> String {
        v > 0 ? String(localized: " (字幕更晚)") : v < 0 ? String(localized: " (字幕更早)") : ""
    }

    @objc func resetDelays(_ sender: Any?) {
        subDelay = 0
        subDelay2 = 0
        persistSubDelays()
        if let e = engine, e.audioDelay != 0 { e.setAudioDelay(0) }
        refreshSubtitles(force: true)
        playerView.showToast(String(localized: "音频和字幕延迟已重置"))
    }

    // MARK: External subtitles

    private func addExternalSubtitle(_ u: URL, select: Bool, name: String? = nil) {
        guard demuxer != nil else { return }
        if let k = externalSubs.firstIndex(where: { $0.url == u }) {
            if select { selectExternal(k) }
            return
        }
        let size = playerView.videoSize
        guard var sub = ExternalSubtitle.load(u, video: url, videoSize: size), !sub.events.isEmpty else {
            playerView.showToast(String(localized: "无法读取字幕: \(u.lastPathComponent)"))
            return
        }
        if let name { sub.name = name }
        externalSubs.append(sub)
        if select { selectExternal(externalSubs.count - 1) }
    }

    private func embeddedCandidates(from d: Demuxer) -> [SubtitleTrackSpec.EmbeddedCandidate] {
        d.subtitleTracks.map {
            SubtitleTrackSpec.EmbeddedCandidate(index: $0.index, language: $0.language, title: $0.title, codec: $0.codec, isBitmap: $0.isBitmap)
        }
    }

    private func externalCandidates() -> [SubtitleTrackSpec.ExternalCandidate] {
        externalSubs.enumerated().map { k, sub in
            SubtitleTrackSpec.ExternalCandidate(index: k, url: sub.url, name: sub.name, hasText: sub.events.contains { $0.text != nil })
        }
    }

    private func specForEmbedded(_ index: Int32, in d: Demuxer) -> SubtitleTrackSpec {
        guard index >= 0, let pos = d.subtitleTracks.firstIndex(where: { $0.index == index }) else { return .off }
        let t = d.subtitleTracks[pos]
        return .embedded(language: t.language, title: t.title, codec: t.codec, ordinal: pos, isBitmap: t.isBitmap)
    }

    private func specForExternal(_ k: Int) -> SubtitleTrackSpec {
        guard externalSubs.indices.contains(k) else { return .off }
        let sub = externalSubs[k]
        return .external(tags: TrackLanguage.fileTags(sub.url), name: sub.name,
                         ext: sub.url.pathExtension.lowercased(), ordinal: k,
                         filePath: sub.url.isFileURL ? sub.url.path : nil)
    }

    private func specForSecond(_ src: SecondSource?) -> SubtitleTrackSpec {
        guard let src else { return .off }
        switch src {
        case .stream(let i):
            guard let d = demuxer else { return .off }
            return specForEmbedded(i, in: d)
        case .external(let k):
            return specForExternal(k)
        }
    }

    private func persistSubDelays() {
        guard let key = currentSubFileKey else { return }
        SubtitleStore.saveDelayPref(fileKey: key, delay1: subDelay, delay2: subDelay2, enabled: shouldPersistSubtitles)
    }

    private func selectExternal(_ k: Int, persist: Bool = true) {
        guard externalSubs.indices.contains(k) else { return }
        if demuxer?.selection.subtitleIndex != nil { engine?.selectSubtitle(-1) }
        activeExternal = k
        let clearedSecond = second == .external(k)
        if clearedSecond { second = nil }   // now the main subtitle
        if persist {
            userChangedPrimarySub = true
            if let scope = currentTrackScope {
                SubtitleStore.saveTrackPref(scope: scope, primary: specForExternal(k),
                                            second: clearedSecond ? .off : nil, enabled: shouldPersistSubtitles)
            }
        }
        refreshSubtitles(force: true)
        onSubtitleChoiceChanged?()
        playerView.showToast(String(localized: "字幕: \(externalSubs[k].name)"))
    }

    @objc func loadSubtitleFile(_ sender: Any?) {
        guard demuxer != nil else { return }
        let p = NSOpenPanel()
        p.allowsMultipleSelection = false
        p.directoryURL = url?.deletingLastPathComponent()
        p.allowedContentTypes = []
        if let w = window {
            p.beginSheetModal(for: w) { [weak self] r in
                if r == .OK, let u = p.url { self?.addExternalSubtitle(u, select: true) }
            }
        }
    }

    @objc func volumeUp(_ sender: Any?) { changeVolume(0.1) }
    @objc func volumeDown(_ sender: Any?) { changeVolume(-0.1) }
    private func changeVolume(_ d: Float) {
        guard let engine, engine.audioRenderer != nil else { return }
        setVolume(engine.volume + d)
    }

    /// Volume 0…2: above 1 the engine amplifies the decoded audio
    private func setVolume(_ v: Float) {
        guard let engine, engine.audioRenderer != nil else { return }
        engine.volume = v
        volume = engine.volume
        playerView.setVolume(volume)
        playerView.showToast(String(localized: "音量 \(Int((engine.volume * 100).rounded()))%"), seconds: 1)
    }

    @objc func toggleInfo(_ sender: Any?) {
        playerView.setInfoVisible(playerView.infoLabel.isHidden)
        tick()
    }

    // MARK: Diagnostics

    /// Recent errors and fallbacks of this session (newest last), for "Copy Diagnostics"
    private var events: [String] = []

    private func logEvent(_ text: String) {
        let t = Diagnostics.clock.string(from: Date())
        // Errors can quote paths and addresses; the report keeps neither
        let clean = text
            .replacingOccurrences(of: #"[A-Za-z][A-Za-z0-9+.-]*://\S+"#, with: "<address>", options: .regularExpression)
            .replacingOccurrences(of: #"/(Users|Volumes|private|tmp|var)/[^\n·]*"#, with: "<path>", options: .regularExpression)
        events.append("\(t)  \(clean)")
        if events.count > 20 { events.removeFirst(events.count - 20) }
    }

    @objc func copyDiagnostics(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Diagnostics.report(player: self), forType: .string)
        if window?.isVisible == true { playerView.showToast(String(localized: "已复制诊断信息，可以粘贴到 GitHub 问题里"), seconds: 3) }
    }

    /// The playback part of the report: what is open and how it plays, with no file name, path or address
    func diagnostics() -> [String]? {
        var lines: [String] = []
        if let e = engine, let d = demuxer, let u = url {
            var source = u.isFileURL ? "local file" : "\(u.scheme ?? "?") stream"
            if RemotePlayback.shared.isRemote(u) { source = "Jellyfin/Emby" }
            else if u.isFileURL, let local = try? u.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal, !local {
                source = "file on a network volume"
            }
            if d.disc != nil { source += ", Blu-ray folder" }
            var head = "Playing: \(source)"
            if !u.pathExtension.isEmpty { head += ", .\(u.pathExtension.lowercased())" }
            if u.isFileURL, let size = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                head += String(format: ", %.2f GB", Double(size) / 1e9)
            }
            head += String(format: ", at %.0f s", e.currentTime)
            lines.append(head)
            lines += infoText(e, d, forReport: true).split(separator: "\n").map { String($0) }
            lines.append("")
            lines.append("Streams")
            lines += d.streamSummary.map { "  " + $0 }
        }
        if !events.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append("Events")
            lines += events.map { "  " + $0 }
        }
        return lines.isEmpty ? nil : lines
    }

    @objc func cycleAudio(_ sender: Any?) {
        guard let d = demuxer, !d.audioTracks.isEmpty else { return }
        let cur = d.audioTracks.firstIndex { $0.index == d.selection.audioIndex } ?? -1
        let t = d.audioTracks[(cur + 1) % d.audioTracks.count]
        selectAudio(t.index)
    }

    /// Order: embedded subtitles 1..n -> external subtitles 1..m -> off -> embedded subtitle 1
    @objc func cycleSubtitle(_ sender: Any?) {
        guard let d = demuxer else { return }
        let n = d.subtitleTracks.count, m = externalSubs.count
        guard n + m > 0 else { return }
        var cur = n + m   // Off
        if let k = activeExternal { cur = n + k }
        else if let k = d.subtitleTracks.firstIndex(where: { $0.index == d.selection.subtitleIndex }) { cur = k }
        let next = (cur + 1) % (n + m + 1)
        if next < n { selectSubtitle(d.subtitleTracks[next].index) }
        else if next < n + m { selectExternal(next - n) }
        else { selectSubtitle(-1) }
    }

    private func selectAudio(_ index: Int32) {
        guard let d = demuxer else { return }
        engine?.selectAudio(index)
        let name = d.audioTracks.first { $0.index == index }?.label ?? String(localized: "关闭")
        playerView.showToast(String(localized: "音轨: \(name)"))
    }

    private func selectSubtitle(_ index: Int32, persist: Bool = true) {
        guard let d = demuxer else { return }
        activeExternal = nil
        let clearedSecond = second == .stream(index)
        if clearedSecond { second = nil }   // now the main subtitle (the demuxer drops it as second)
        engine?.selectSubtitle(index)
        if persist {
            userChangedPrimarySub = true
            if let scope = currentTrackScope {
                SubtitleStore.saveTrackPref(scope: scope, primary: specForEmbedded(index, in: d),
                                            second: clearedSecond ? .off : nil, enabled: shouldPersistSubtitles)
            }
        }
        onSubtitleChoiceChanged?()
        let name = d.subtitleTracks.first { $0.index == index }?.label ?? String(localized: "关闭")
        playerView.showToast(String(localized: "字幕: \(name)"))
    }

    @objc private func audioItemChosen(_ item: NSMenuItem) { selectAudio(Int32(item.tag)) }
    @objc private func subtitleItemChosen(_ item: NSMenuItem) {
        if item.tag >= Self.externalTag { selectExternal(item.tag - Self.externalTag) } else { selectSubtitle(Int32(item.tag)) }
    }

    // MARK: Second subtitle

    /// Every subtitle in menu order (embedded tracks, then external files), with its name
    private var allSubtitleSources: [(source: SecondSource, name: String)] {
        guard let d = demuxer else { return [] }
        return d.subtitleTracks.map { (.stream($0.index), $0.label) } + externalSubs.indices.map { (.external($0), externalSubs[$0].name) }
    }

    /// Why a subtitle cannot be the second one right now, or nil if it can
    private func secondUnavailableReason(_ src: SecondSource) -> String? {
        switch src {
        case .stream(let i):
            if activeExternal == nil && demuxer?.selection.subtitleIndex == i { return String(localized: "正用作主字幕") }
            if demuxer?.subtitleTracks.first(where: { $0.index == i })?.isBitmap == true { return String(localized: "图形字幕, 不支持") }
        case .external(let k):
            if activeExternal == k { return String(localized: "正用作主字幕") }
            if externalSubs.indices.contains(k), externalSubs[k].events.allSatisfy({ $0.text == nil }) {
                return String(localized: "图形字幕, 不支持")
            }
        }
        return nil
    }

    private func name(of src: SecondSource) -> String {
        allSubtitleSources.first { $0.source == src }?.name ?? "?"
    }

    var hasSecondSubtitle: Bool { second != nil }
    /// The second subtitle can be offered at all: there are at least two subtitles to choose from
    var canUseSecondSubtitle: Bool { allSubtitleSources.count >= 2 }

    private func selectSecond(_ src: SecondSource?, persist: Bool = true) {
        guard engine != nil else { return }
        if let src, secondUnavailableReason(src) != nil { return }
        if case .stream(let old) = second, src != .stream(old) { engine?.selectSecondSubtitle(-1) }
        if case .stream(let i) = src, second != src { engine?.selectSecondSubtitle(i) }
        second = src
        if persist {
            userChangedSecondSub = true
            if let scope = currentTrackScope {
                SubtitleStore.saveTrackPref(scope: scope, second: specForSecond(src), enabled: shouldPersistSubtitles)
            }
        }
        refreshSubtitles(force: true)
        onSubtitleChoiceChanged?()
        let n = src.map { name(of: $0) } ?? String(localized: "关闭")
        playerView.showToast(String(localized: "第二字幕: \(n)"))
    }

    /// Scripted tests (--sub2 n): the n-th subtitle in menu order as the second subtitle, 0 = off
    func selectSecondSubtitle(menuPosition n: Int) {
        let all = allSubtitleSources
        selectSecond(n > 0 && n <= all.count ? all[n - 1].source : nil)
    }

    /// ⇧S: the next subtitle that can be the second one, then off
    @objc func cycleSecondSubtitle(_ sender: Any?) {
        let choices = allSubtitleSources.map(\.source).filter { secondUnavailableReason($0) == nil }
        guard !choices.isEmpty else {
            if demuxer != nil { playerView.showToast(String(localized: "没有可用作第二字幕的文字字幕")) }
            return
        }
        let cur = second.flatMap { choices.firstIndex(of: $0) } ?? choices.count
        let next = (cur + 1) % (choices.count + 1)
        selectSecond(next < choices.count ? choices[next] : nil)
    }

    @objc private func secondItemChosen(_ item: NSMenuItem) {
        guard let src = item.representedObject as? Int else { selectSecond(nil); return }
        selectSecond(src >= Self.externalTag ? .external(src - Self.externalTag) : .stream(Int32(src)))
    }

    /// Second subtitle menu: Off, then every subtitle; ones that cannot be the second (the main one, bitmap
    /// subtitles) are shown greyed out with the reason
    func makeSecondSubtitleMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let off = NSMenuItem(title: String(localized: "关闭"), action: #selector(secondItemChosen(_:)), keyEquivalent: "")
        off.target = self
        off.state = second == nil ? .on : .off
        m.addItem(off)
        let all = allSubtitleSources
        if !all.isEmpty { m.addItem(.separator()) }
        for (src, title) in all {
            let reason = secondUnavailableReason(src)
            let it = NSMenuItem(title: reason.map { "\(title) — \($0)" } ?? title, action: #selector(secondItemChosen(_:)), keyEquivalent: "")
            it.target = self
            switch src {
            case .stream(let i): it.representedObject = Int(i)
            case .external(let k): it.representedObject = Self.externalTag + k
            }
            it.isEnabled = reason == nil
            it.state = second == src ? .on : .off
            m.addItem(it)
        }
        return m
    }

    /// For the info panel and diagnostics
    private var secondLabel: String? { second.map { name(of: $0) } }

    /// Audio track menu (shared by the controls button and the menu bar)
    func makeAudioMenu() -> NSMenu {
        let m = NSMenu()
        guard let d = demuxer, !d.audioTracks.isEmpty else {
            m.addItem(withTitle: String(localized: "无音轨"), action: nil, keyEquivalent: "")
            return m
        }
        for t in d.audioTracks {
            let it = NSMenuItem(title: t.label, action: #selector(audioItemChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = Int(t.index)
            it.state = t.index == d.selection.audioIndex ? .on : .off
            m.addItem(it)
        }
        return m
    }

    /// includeSecond: add the "Second Subtitle" submenu (not in the quick settings, which has its own page for it)
    func makeSubtitleMenu(includeSecond: Bool = true) -> NSMenu {
        let m = NSMenu()
        guard let d = demuxer else {
            m.addItem(withTitle: String(localized: "无字幕"), action: nil, keyEquivalent: "")
            return m
        }
        let off = NSMenuItem(title: String(localized: "关闭"), action: #selector(subtitleItemChosen(_:)), keyEquivalent: "")
        off.target = self
        off.tag = -1
        off.state = d.selection.subtitleIndex == nil && activeExternal == nil ? .on : .off
        m.addItem(off)
        if !d.subtitleTracks.isEmpty || !externalSubs.isEmpty { m.addItem(.separator()) }
        for t in d.subtitleTracks {
            let it = NSMenuItem(title: t.label, action: #selector(subtitleItemChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = Int(t.index)
            it.state = activeExternal == nil && t.index == d.selection.subtitleIndex ? .on : .off
            m.addItem(it)
        }
        for (k, x) in externalSubs.enumerated() {
            let it = NSMenuItem(title: x.name, action: #selector(subtitleItemChosen(_:)), keyEquivalent: "")
            it.target = self
            it.tag = Self.externalTag + k
            it.state = activeExternal == k ? .on : .off
            m.addItem(it)
        }
        if includeSecond && canUseSecondSubtitle {
            m.addItem(.separator())
            let sec = NSMenuItem(title: String(localized: "第二字幕"), action: nil, keyEquivalent: "")
            sec.submenu = makeSecondSubtitleMenu()
            m.addItem(sec)
        }
        m.addItem(.separator())
        let load = NSMenuItem(title: String(localized: "加载字幕文件…"), action: #selector(loadSubtitleFile(_:)), keyEquivalent: "")
        load.target = self
        m.addItem(load)
        return m
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let n = Int(Prefs.skipSeconds)   // Skip interval can be changed in settings
        if item.action == #selector(seekForward(_:)) { item.title = String(localized: "前进 \(n) 秒") }
        if item.action == #selector(seekBackward(_:)) { item.title = String(localized: "后退 \(n) 秒") }
        switch item.action {
        case #selector(togglePause(_:)):
            item.title = (engine?.playing ?? false) ? String(localized: "暂停") : String(localized: "播放")
            return engine != nil
        case #selector(toggleInfo(_:)):
            item.state = playerView.infoLabel.isHidden ? .off : .on
            return engine != nil
        case #selector(toggleQuickSettings(_:)): return engine != nil
        case #selector(seekForward(_:)), #selector(seekBackward(_:)), #selector(seekForwardLong(_:)),
             #selector(seekBackwardLong(_:)), #selector(restartFromBeginning(_:)), #selector(cycleAudio(_:)),
             #selector(cycleSubtitle(_:)), #selector(cycleSecondSubtitle(_:)), #selector(volumeUp(_:)), #selector(volumeDown(_:)),
             #selector(speedUp(_:)), #selector(speedDown(_:)), #selector(speedReset(_:)),
             #selector(audioDelayUp(_:)), #selector(audioDelayDown(_:)), #selector(subDelayUp(_:)),
             #selector(subDelayDown(_:)), #selector(resetDelays(_:)), #selector(loadSubtitleFile(_:)):
            return engine != nil
        case #selector(cycleAspect(_:)), #selector(takeScreenshot(_:)), #selector(copyScreenshot(_:)): return engine?.hasVideo == true
        case #selector(togglePiP(_:)):
            item.title = extras.pipActive ? String(localized: "退出画中画") : String(localized: "画中画")
            return extras.pipPossible
        case #selector(toggleFloatOnTop(_:)):
            item.state = extras.floatOnTop ? .on : .off
            return true
        case #selector(cycleABLoop(_:)):
            // A set but not B: "Set B Point"; while looping: "Cancel A-B Loop"
            item.title = extras.loopB != nil ? String(localized: "取消 A-B 循环")
                       : extras.loopA != nil ? String(localized: "设置 B 点") : String(localized: "A-B 循环")
            item.state = extras.loopB != nil ? .on : .off
            return engine?.canSeek ?? false
        case #selector(stepFrameForward(_:)), #selector(stepFrameBackward(_:)):
            return engine?.canSeek == true && demuxer?.audioOnly == false
        case #selector(playNext(_:)): return trackNav.hasNext
        case #selector(playPrevious(_:)): return trackNav.hasPrevious
        case #selector(nextChapter(_:)), #selector(previousChapter(_:)): return !chapters.isEmpty
        default:
            return true
        }
    }

    // MARK: Periodic refresh

    private func tick() {
        guard let engine, let d = demuxer else { return }
        let t = engine.currentTime
        // The buffered range is shown only for network playback (local files read fast; showing it would only be noise)
        let buffered = d.isNetwork ? t + engine.stats.aheadSeconds : nil
        playerView.updateTime(current: t, duration: engine.duration, playing: engine.playing, bufferedUntil: buffered)
        playerView.refreshDynamicRangeIfNeeded()
        extras.tick()
        nowPlaying.tick()
        skipController.tick()
        if engine.playing && engine.isAtEnd && t >= engine.duration - 0.1 {
            if let url { ResumeStore.save(engine.duration, duration: engine.duration, for: url) }   // Finished: clear the resume position, mark watched in the library
            if Prefs.autoPlayNext, let target = trackNav.next, !advancing {
                advancing = true   // Play the next episode in the library or next item in the folder automatically
                // The ones after it are tried if it can't be played (at most five)
                switch target {
                case .file(let n):
                    let rest = playlistIndex.map { Array(playlist.dropFirst($0 + 2).prefix(5)) } ?? []
                    DispatchQueue.main.async { [weak self] in
                        self?.open(n, automatically: true)
                        self?.advanceRest = rest
                        self?.playerView.showToast(String(localized: "下一个: \(NetSource.title(n))"))
                    }
                case .library(let id, _):
                    let resolved = libraryOpenTarget?(id)
                    let rest = libraryUpcomingURLs?(id) ?? []
                    if let resolved {
                        DispatchQueue.main.async { [weak self] in
                            self?.open(resolved.url, startAt: resolved.startAt, automatically: true)
                            self?.advanceRest = rest
                            self?.playerView.showToast(String(localized: "下一个: \(resolved.title)"))
                        }
                    } else {
                        advancing = false
                    }
                }
                return
            }
            engine.setPlaying(false)   // When finished, stay on the last frame
        }
        updateNetworkStatus(engine)
        if !playerView.infoLabel.isHidden { playerView.infoLabel.stringValue = infoText(engine, d); playerView.needsLayout = true }
    }

    /// Buffering message, download speed, network errors
    private func updateNetworkStatus(_ e: PlaybackEngine) {
        let st = e.stats
        let now = CFAbsoluteTimeGetCurrent()
        rateSamples.append((now, st.bytesRead))
        rateSamples.removeAll { now - $0.t > 3 }
        if let first = rateSamples.first, now - first.t > 0.5 {
            downloadRate = Double(st.bytesRead - first.bytes) / (now - first.t)
        }
        if st.bytesRead != lastProgress.bytes { lastProgress = (now, st.bytesRead) }
        if let err = st.error {
            playerView.setBusy(String(localized: "网络中断: \(err)。按空格重新连接"), spinning: false)
            if shownError != err { shownError = err; playerView.showControls() }
            return
        }
        guard st.buffering else { bufferingSince = nil; playerView.setBusy(nil); return }
        if bufferingSince == nil { bufferingSince = now }
        // No progress while waiting for data: message after 10 seconds, give up after 60
        let stuck = e.demuxer.isNetwork ? now - max(lastProgress.t, bufferingSince!) : 0
        if stuck > 60 { e.giveUp(String(localized: "服务器 60 秒没有响应")); return }
        // The short wait after a seek in a local file is not shown, to avoid a flash
        guard now - bufferingSince! > (e.demuxer.isNetwork ? 0.2 : 0.8) else { return }
        if st.reconnecting > 0 {
            playerView.setBusy(String(localized: "网络中断, 正在重连 (\(st.reconnecting)/5)…"))
        } else if stuck > 10 {
            playerView.setBusy(String(localized: "服务器没有响应, 正在重试… \(Int(stuck)) 秒"))
        } else {
            let pct = st.targetAhead > 0 ? min(99, Int(st.aheadSeconds / st.targetAhead * 100)) : 0
            var text = st.targetAhead > 0 ? String(localized: "缓冲中 \(max(0, pct))%") : String(localized: "正在读取…")
            if e.demuxer.isNetwork { text += "  " + Self.formatRate(downloadRate) }
            playerView.setBusy(text)
        }
    }

    static func formatRate(_ bytesPerSec: Double) -> String {
        let mbps = bytesPerSec * 8 / 1_000_000
        return mbps >= 10 ? String(format: "%.0f Mbps", mbps) : String(format: "%.1f Mbps", mbps)
    }

    /// forReport: for "Copy Diagnostics", without the source line (it holds the path or address)
    private func infoText(_ e: PlaybackEngine, _ d: Demuxer, forReport: Bool = false) -> String {
        let i = d.info
        let screen = window?.screen ?? NSScreen.main
        let edrNow = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        let edrMax = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        let vr = e.videoRenderer
        let status = vr.status == .failed ? String(localized: "失败: \(vr.error?.localizedDescription ?? "?")")
                   : vr.status == .rendering ? String(localized: "正常") : String(localized: "等待")
        var hdr = i.transfer
        if i.hasMDCV { hdr += " + MDCV" }
        if i.hasCLL { hdr += " + CLL" }
        if i.hdrInBitstream { hdr += String(localized: " (来自码流)") }
        var dv = i.dovi?.label ?? String(localized: "无")
        if !i.doviNote.isEmpty { dv += String(localized: " (\(i.doviNote), RPU 已转 \(d.rpuConverted) 失败 \(d.rpuFailed + d.rpuMissing))") }
        var audio = d.audioTracks.isEmpty ? String(localized: "无音轨") : String(localized: "关闭")
        let sel = d.selection
        if let a = sel.audioLabel { audio = a }
        if forReport, let ai = sel.audioIndex, let t = d.audioTracks.first(where: { $0.index == ai }), !t.title.isEmpty {
            audio = audio.replacingOccurrences(of: " " + t.title, with: "")   // track titles come from the file: left out
        }
        if let ar = e.audioRenderer, ar.status == .failed { audio += String(localized: "  失败: \(ar.error?.localizedDescription ?? "?")") }
        var sub = d.subtitleTracks.isEmpty && externalSubs.isEmpty ? String(localized: "无字幕轨") : String(localized: "关闭")
        // The report keeps no names: an external file appears by its extension, a track without its title
        let external = { (k: Int) in forReport ? "external .\(self.externalSubs[k].url.pathExtension.lowercased())" : self.externalSubs[k].name }
        let track = { (t: Track) in forReport && !t.title.isEmpty ? t.label.replacingOccurrences(of: " " + t.title, with: "") : t.label }
        if let k = activeExternal { sub = external(k) + String(localized: " (\(externalSubs[k].events.count) 条)") }
        if let si = sel.subtitleIndex, let t = d.subtitleTracks.first(where: { $0.index == si }) {
            sub = track(t) + (sel.subtitleIsBitmap ? String(localized: " (图形)") : String(localized: " (文本)"))
        }
        if let src = second {
            var s2 = secondLabel ?? "?"
            switch src {
            case .external(let k) where externalSubs.indices.contains(k): s2 = external(k)
            case .stream(let i): if let t = d.subtitleTracks.first(where: { $0.index == i }) { s2 = track(t) }
            default: break
            }
            sub += String(localized: "  ·  第二字幕 \(s2) (延迟 \(String(format: "%+.1f", subDelay2))s)")
        }
        // Whether HDR actually reaches the screen: HDR content and the system giving the window headroom above SDR white
        let hdrContent = !d.audioOnly && (i.dovi != nil || i.transfer.contains("PQ") || i.transfer.contains("HLG"))
        let headroom = String(format: "%.2f", edrNow), headroomMax = String(format: "%.2f", edrMax)
        let hdrOutput: String
        if !hdrContent {
            hdrOutput = String(localized: "SDR 内容")
        } else if #available(macOS 26.0, *), !Prefs.hdrOutput {
            hdrOutput = String(localized: "已关闭 (设置), 按 SDR 显示")
        } else if edrMax <= 1.01 {
            hdrOutput = String(localized: "未生效：这块屏幕不支持 HDR，已转为 SDR 显示")
        } else if edrNow > 1.01 {
            hdrOutput = String(localized: "已生效 · 亮度余量 \(headroom)× (最大 \(headroomMax)×)")
        } else {
            hdrOutput = String(localized: "未生效：系统当前没有提供 HDR 亮度余量 (最大 \(headroomMax)×)")
        }
        let videoLine = d.audioOnly ? String(localized: "纯音频") + (d.coverArt != nil ? String(localized: " (带封面)") : "")
            : String(localized: "\(i.codec.uppercased())  \(i.width)×\(i.height)  \(String(format: "%.3g", i.fps)) fps  标签 \(i.tag)")
              + (d.disc.map { "  " + String(localized: "蓝光 \($0.playlist) (\($0.clips.count) 段)") } ?? "")
        return String(localized: """
         视频  \(videoLine)
         HDR   \(hdr)
         HDR 输出  \(hdrOutput)
         杜比视界  \(dv)
         解码  \(i.decoder)   渲染  系统 (AVSampleBufferDisplayLayer)  \(status)
         音频  \(audio)
         字幕  \(sub)
         速度 \(Self.speedLabel(e.rate))  音频延迟 \(String(format: "%+.2f", e.audioDelay))s  字幕延迟 \(String(format: "%+.1f", subDelay))s
         章节 \(chapters.count)  文件夹 \(playlistIndex.map { "\($0 + 1)/\(playlist.count)" } ?? "-")
         已送入  视频 \(e.videoEnqueued) 帧  音频 \(e.audioEnqueued) 块
         \(bufferLine(e, source: !forReport))
        """)
    }

    private func bufferLine(_ e: PlaybackEngine, source: Bool = true) -> String {
        let st = e.stats
        var s = String(format: String(localized: "缓冲  已预读 %.1f 秒 / %d MB"), st.aheadSeconds, st.bufferedBytes >> 20)
        if e.demuxer.isNetwork {
            s += String(localized: "  读取 \(Self.formatRate(downloadRate))  卡顿 \(st.stalls) 次")
            if source, let u = url { s += String(localized: "\n 来源  \(u.isFileURL ? String(localized: "网络磁盘 ") + u.path : NetSource.displayString(u))") }
        }
        return s
    }

    // MARK: Subtitles

    private func addSubtitle(_ ev: SubEvent) {
        // ASS: events go to libass (which removes duplicates itself), not the ordinary text display
        if !ev.assLines.isEmpty, let a = ass, a.source == "stream:\(ev.stream)" {
            for l in ev.assLines { a.add(line: l, start: ev.start, end: ev.end) }
            return
        }
        // Subtitles back-filled after a seek may duplicate ones read normally
        if subEvents.contains(where: { $0.stream == ev.stream && $0.start == ev.start && $0.text == ev.text
                                      && $0.images.count == ev.images.count }) { return }
        // An older "until the next one" event of the same stream ends when a new one starts
        for k in subEvents.indices where subEvents[k].stream == ev.stream && subEvents[k].end == .infinity && subEvents[k].start <= ev.start {
            subEvents[k].end = ev.start
        }
        subEvents.append(ev)
    }

    /// Whether the current subtitle is ASS: if so, makes sure the libass track matches the current choice and returns the renderer
    private func activeAss() -> AssRenderer? {
        var want: String?
        if let k = activeExternal {
            if externalSubs[k].assData != nil { want = "file:\(externalSubs[k].url.path)" }
        } else if let sel = demuxer?.selection, let si = sel.subtitleIndex, sel.subtitleIsASS {
            want = "stream:\(si)"
        }
        guard let want else { return nil }
        if ass == nil { ass = AssRenderer(fonts: demuxer?.fonts ?? []) }
        guard let a = ass else { return nil }
        if a.source != want {
            if let k = activeExternal, let data = externalSubs[k].assData {
                a.setTrack(file: data, source: want)
            } else if let sel = demuxer?.selection, let si = sel.subtitleIndex {
                a.setTrack(header: sel.subtitleHeader, source: want)
                // Add the events already received
                for ev in subEvents where ev.stream == si {
                    for l in ev.assLines { a.add(line: l, start: ev.start, end: ev.end) }
                }
            }
        }
        return a
    }

    /// Text and bitmap subtitle events showing at time t (not ASS)
    private func activeEvents(at t: Double) -> [SubEvent] {
        let source: [SubEvent]
        if let k = activeExternal {
            source = externalSubs[k].events
        } else {
            subEvents.removeAll { $0.end < t - 30 }
            let main = demuxer?.selection.subtitleIndex
            source = subEvents.filter { $0.stream == main }
        }
        return source.filter { $0.start <= t && t < $0.end && ($0.text != nil || !$0.images.isEmpty) }
    }

    /// Text events of the second subtitle showing at time t (its own delay already applied by the caller).
    /// ASS lines placed with \\pos or \\move are signs, not dialogue, and are left out of the plain-text second subtitle.
    private func secondEvents(at t: Double) -> [SubEvent] {
        let source: [SubEvent]
        switch second {
        case nil: return []
        case .stream(let i): source = subEvents.filter { $0.stream == i }
        case .external(let k): source = externalSubs.indices.contains(k) ? externalSubs[k].events : []
        }
        return source.filter { ev in
            guard ev.start <= t, t < ev.end, let text = ev.text, !text.isEmpty else { return false }
            return ev.assLines.isEmpty || !ev.assLines.allSatisfy { $0.contains("\\pos(") || $0.contains("\\move(") }
        }
    }

    private var mainSubtitleOn: Bool { activeExternal != nil || demuxer?.selection.subtitleIndex != nil }

    /// The subtitles showing now, drawn for a screenshot of the given size (ASS is rendered again by libass at that size)
    private func subtitleOverlay(size: CGSize) -> CGImage? {
        guard let engine else { return nil }
        let t = engine.currentTime - subDelay
        let second = secondEvents(at: engine.currentTime - subDelay2)
        if let a = activeAss() {
            let st = SubtitleStyle.current
            let r = a.render(at: t, frame: size, video: playerView.videoSize, margins: (0, 0, 0, 0),
                             fontScale: st.scale, linePosition: st.assLinePosition, force: true)
            shownSubsKey = ""   // the renderer now holds the screenshot size: redraw the screen at its own size next time
            var events: [SubEvent] = []
            if let img = r?.image, let rect = r?.rect {
                var ev = SubEvent(start: 0, end: .infinity, text: nil, canvas: size)
                ev.canvasIsVisibleArea = true
                ev.images = [(img, rect)]
                events = [ev]
            }
            return PlayerView.subtitleOverlay(events, second: second, size: size)
        }
        return PlayerView.subtitleOverlay(activeEvents(at: t), second: second, primaryOn: mainSubtitleOn, size: size)
    }

    private func refreshSubtitles(force: Bool = false) {
        guard let engine else { return }
        let t = engine.currentTime - subDelay   // Subtitle delay: positive = subtitles later
        let second = secondEvents(at: engine.currentTime - subDelay2)
        let secondKey = second.map { "\($0.start)|\($0.text ?? "")" }.joined(separator: ";")
        if let a = activeAss() {
            let scale = window?.backingScaleFactor ?? 2
            let vr = playerView.videoRect, pr = playerView.pictureRect
            let frame = CGSize(width: (vr.width * scale).rounded(), height: (vr.height * scale).rounded())
            // When cropping to fill, the picture extends past the visible area: negative margins (y axis up; the top margin uses maxY)
            let px = { (v: CGFloat) in Int((v * scale).rounded()) }
            let margins = (top: px(vr.maxY - pr.maxY), bottom: px(pr.minY - vr.minY),
                           left: px(pr.minX - vr.minX), right: px(vr.maxX - pr.maxX))
            let st = SubtitleStyle.current
            let wasAss = shownSubsKey == "ass"
            if let r = a.render(at: t, frame: frame, video: playerView.videoSize, margins: margins,
                                fontScale: st.scale, linePosition: st.assLinePosition, force: force || !wasAss) {
                var ev = SubEvent(start: 0, end: .infinity, text: nil, canvas: frame)
                ev.canvasIsVisibleArea = true
                if let img = r.image { ev.images = [(img, r.rect)] }
                ev.lowerTop = a.lowerTop
                shownAss = r.image == nil ? [] : [ev]
            } else if wasAss && !force && secondKey == shownSecondKey {
                return   // nothing changed
            }
            shownSubsKey = "ass"
            shownSecondKey = secondKey
            playerView.showSubtitles(shownAss, second: second)
            return
        }
        let active = activeEvents(at: t)
        let key = active.map { "\($0.start)|\($0.text ?? "")|\($0.images.count)" }.joined(separator: ";") + "\(playerView.bounds.size)"
        if force || key != shownSubsKey || secondKey != shownSecondKey {
            shownSubsKey = key
            shownSecondKey = secondKey
            playerView.showSubtitles(active, second: second, primaryOn: mainSubtitleOn)
        }
    }

    // MARK: PlayerViewDelegate

    func playerViewTogglePause() { togglePause() }
    func playerViewSkip(_ seconds: Double) { seek(by: seconds) }
    func playerViewSkipSegment() { _ = skipController.triggerCurrent() }
    func playerViewPrevious() { playPrevious(nil) }
    func playerViewNext() { playNext(nil) }
    func playerViewTogglePiP() { extras.togglePiP() }
    func playerViewSetVolume(_ v: Float) {
        volume = max(0, min(1, v))
        engine?.volume = volume
    }
    func playerViewAdjustVolume(by d: Float) { setVolume((engine?.volume ?? volume) + d) }

    // Scripted tests: --do testScrollUp@2 etc. (see docs/development.md)
    @objc func testScrollUp(_ sender: Any?) { playerView.testScroll(up: 60, right: 0); print("[test] volume \(volume)") }
    @objc func testScrollDown(_ sender: Any?) { playerView.testScroll(up: -60, right: 0); print("[test] volume \(volume)") }
    @objc func testScrollRight(_ sender: Any?) {
        let before = engine?.currentTime ?? 0
        playerView.testScroll(up: 0, right: 200)
        print(String(format: "[test] scroll seek %.1f → %.1f", before, engine?.currentTime ?? 0))
    }
    /// Testing: stall the main thread for 3 s, so HangWatch has something to report
    @objc func testBlockMain(_ sender: Any?) { Thread.sleep(forTimeInterval: 3) }

    @objc func testPinch(_ sender: Any?) {
        let before = window?.frame.width ?? 0
        playerViewMagnify(by: 0.8)
        print("[test] pinch width \(Int(before)) → \(Int(window?.frame.width ?? 0))")
    }
    @objc func testHoverPreview(_ sender: Any?) {
        playerView.testHover(fraction: 0.6)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            print("[test] preview shown: \(self?.playerView.previewShown ?? false)"); fflush(stdout)
        }
    }
    @objc func testNavState(_ sender: Any?) {
        print("[nav] \(playerView.testNavSummary) title=\(window?.title ?? "")"); fflush(stdout)
    }
    @objc func testClickNext(_ sender: Any?) { playerView.testClickNext() }
    @objc func testClickPrev(_ sender: Any?) { playerView.testClickPrev() }
    @objc func testResizeMin(_ sender: Any?) {
        guard let w = window else { return }
        w.setContentSize(w.minSize)
        playerView.layoutSubtreeIfNeeded()
    }
    @objc func testSkipState(_ sender: Any?) {
        print("[skip] \(skipController.testSummary)"); fflush(stdout)
    }
    @objc func testTriggerSkip(_ sender: Any?) { playerView.testClickSkip() }

    /// Pinch: resize the window about its centre, keeping its shape
    func playerViewMagnify(by factor: CGFloat) {
        guard let w = window, !w.styleMask.contains(.fullScreen), let screen = w.screen ?? NSScreen.main else { return }
        let content = w.contentRect(forFrameRect: w.frame)
        guard content.width > 0, content.height > 0 else { return }
        let aspect = content.height / content.width
        let limit = screen.visibleFrame
        let maxW = min(limit.width, limit.height / aspect)
        let width = max(w.minSize.width, min(maxW, content.width * factor))
        guard abs(width - content.width) >= 1 else { return }
        var r = CGRect(x: content.midX - width / 2, y: content.midY - width * aspect / 2, width: width, height: width * aspect)
        r.origin.x = max(limit.minX, min(limit.maxX - r.width, r.minX))
        r.origin.y = max(limit.minY, min(limit.maxY - r.height, r.minY))
        w.setFrame(w.frameRect(forContentRect: r), display: true)
    }

    func playerViewSeek(toFraction f: Double) {
        guard let e = engine else { return }
        if !reconnectIfFailed(at: f * e.duration) { e.seek(to: f * e.duration) }
    }
    func playerViewToggleFullScreen() { window?.toggleFullScreen(nil) }
    func playerViewOpen(_ url: URL) { open(url) }
    func playerViewAudioMenu() -> NSMenu { makeAudioMenu() }
    func playerViewQuickSettings() { toggleQuickSettings(nil) }
    @objc func toggleQuickSettings(_ sender: Any?) { quickSettings.toggle() }
    func playerViewSubtitleMenu() -> NSMenu { makeSubtitleMenu() }
    var playerViewIsPlaying: Bool { engine?.playing ?? false }

    // MARK: Screenshots (⇧⌘S to a file, ⌃⇧⌘S to the clipboard; see Screenshot.swift)

    @objc func takeScreenshot(_ sender: Any?) { screenshot(toClipboard: false) }
    @objc func copyScreenshot(_ sender: Any?) { screenshot(toClipboard: true) }

    private func screenshot(toClipboard: Bool) {
        guard let engine, let d = demuxer, engine.hasVideo else { return }
        guard #available(macOS 14.4, *) else {
            playerView.showToast(String(localized: "截图需要 macOS 14.4 或更高版本"))
            return
        }
        let time = engine.currentTime, video = url, sar = d.info.sar, rotation = d.info.rotation
        let keepHDR = Screenshot.keepHDR, dir = Screenshot.folder
        // Dolby Vision P5 frames come out of the renderer still in IPT: convert them with this frame's RPU
        let isP5 = d.stillsNeedP5Conversion
        let p5RPU = isP5 ? d.rpuLog.rpu(at: time) : nil
        engine.copyDisplayedFrame { [weak self] frame in
            guard let self else { return }
            guard let frame else { self.playerView.showToast(String(localized: "截图失败: 还没有画面")); return }
            print("[screenshot] \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame)) fmt=\(fourCC(CVPixelBufferGetPixelFormatType(frame))) "
                  + "tf=\(CVBufferCopyAttachment(frame, kCVImageBufferTransferFunctionKey, nil) as? String ?? "-") "
                  + "prim=\(CVBufferCopyAttachment(frame, kCVImageBufferColorPrimariesKey, nil) as? String ?? "-") p5=\(isP5) rpu=\(p5RPU?.count ?? 0)")
            let overlay = Screenshot.includeSubtitles
                ? self.subtitleOverlay(size: Screenshot.outputSize(frame, sar: sar, rotation: rotation)) : nil
            DispatchQueue.global(qos: .userInitiated).async {
                var pb = frame
                if isP5 {
                    let start = CFAbsoluteTimeGetCurrent()
                    guard let rpu = p5RPU, let mapper = DoviMapper(rpuNAL: rpu), let rgb = mapper.convert(frame) else {
                        DispatchQueue.main.async { self.playerView.showToast(String(localized: "截图失败: 无法转换杜比视界画面")) }
                        return
                    }
                    print(String(format: "[screenshot] P5 converted in %.0f ms", (CFAbsoluteTimeGetCurrent() - start) * 1000))
                    if ProcessInfo.processInfo.environment["LUCE_DOVI_DEBUG"] != nil { print(mapper) }
                    pb = rgb
                }
                let hdr = Screenshot.isHDR(pb)
                let img = Screenshot.image(pb, sar: sar, rotation: rotation)
                var message: String
                if toClipboard {
                    message = Screenshot.copyToPasteboard(img, hdr: hdr, overlay: overlay)
                        ? String(localized: "截图已拷贝到剪贴板") : String(localized: "截图失败")
                } else if let enc = Screenshot.encode(img, hdr: hdr, keepHDR: keepHDR, overlay: overlay) {
                    let file = Screenshot.fileURL(for: video, at: time, ext: enc.ext, in: dir)
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try enc.data.write(to: file)
                        message = String(localized: "截图已保存: \(file.lastPathComponent)")
                        print("[screenshot] saved \(file.path)")
                    } catch {
                        message = String(localized: "截图保存失败: \(error.localizedDescription)")
                    }
                } else {
                    message = String(localized: "截图失败")
                }
                DispatchQueue.main.async { self.playerView.showToast(message) }
            }
        }
    }

    // MARK: Subtitle size and position (⌥= ⌥- ⌥↑ ⌥↓ ⌥0; also in the Audio & Subtitles menu and Settings)

    @objc func subtitleBigger(_ sender: Any?) { adjustSubtitle(scale: 2 * SubtitleStyle.scaleStep) }
    @objc func subtitleSmaller(_ sender: Any?) { adjustSubtitle(scale: -2 * SubtitleStyle.scaleStep) }
    @objc func subtitleUp(_ sender: Any?) { adjustSubtitle(raise: 2 * SubtitleStyle.raiseStep) }
    @objc func subtitleDown(_ sender: Any?) { adjustSubtitle(raise: -2 * SubtitleStyle.raiseStep) }
    @objc func subtitleResetStyle(_ sender: Any?) {
        SubtitleStyle.resetSizeAndPosition()
        let st = SubtitleStyle.current
        playerView.showToast(String(localized: "字幕大小 \(st.scaleText)") + "   " + st.raiseText, seconds: 1.5)
    }
    private func adjustSubtitle(scale ds: Double = 0, raise dr: Double = 0) {
        let st = SubtitleStyle.current
        if ds != 0 { SubtitleStyle.setScale(st.scale + ds) }
        if dr != 0 { SubtitleStyle.setRaise(st.raise + dr) }
        let now = SubtitleStyle.current
        playerView.showToast(ds != 0 ? String(localized: "字幕大小 \(now.scaleText)") : String(localized: "字幕位置: \(now.raiseText)"), seconds: 1)
    }

    func playerViewKeyDown(_ e: NSEvent) -> Bool {
        let shift = e.modifierFlags.contains(.shift)
        if e.modifierFlags.contains(.option) && !e.modifierFlags.contains(.command) {
            // ⌥ keys adjust subtitles (normally the menu handles them first; this covers windows without the menu)
            switch e.keyCode {
            case 126: subtitleUp(nil)
            case 125: subtitleDown(nil)
            case 24: subtitleBigger(nil)    // =
            case 27: subtitleSmaller(nil)   // -
            case 29: subtitleResetStyle(nil)   // 0
            default: return false
            }
            return true
        }
        if e.modifierFlags.contains(.command) {
            // ⌘V: paste a URL or file to open it
            guard e.charactersIgnoringModifiers?.lowercased() == "v", let u = PlayerView.mediaURL(from: .general) else { return false }
            open(u)
            return true
        }
        switch e.keyCode {
        case 49: togglePause()                          // Space
        case 123: seek(by: shift ? -60 : -Prefs.skipSeconds)   // ←
        case 124: seek(by: shift ? 60 : Prefs.skipSeconds)     // →
        case 126: changeVolume(0.1)                     // ↑
        case 125: changeVolume(-0.1)                    // ↓
        case 121: nextChapter(nil)                      // Page Down
        case 116: previousChapter(nil)                  // Page Up
        case 48:                                        // Tab skips active intro/credits prompt
            if !skipController.triggerCurrent() { return false }
        case 53:                                        // Esc leaves full screen
            if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) } else { return false }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "f": window?.toggleFullScreen(nil)
            case "n": playNext(nil)
            case "p": playPrevious(nil)
            case "]": speedUp(nil)
            case "[": speedDown(nil)
            case "\\": speedReset(nil)
            case "=": audioDelayUp(nil)
            case "-": audioDelayDown(nil)
            case "x": subDelayUp(nil)
            case "z": subDelayDown(nil)
            case "i": toggleInfo(nil)
            case "c": toggleQuickSettings(nil)
            case "a": cycleAudio(nil)
            case "s": if shift { cycleSecondSubtitle(nil) } else { cycleSubtitle(nil) }
            case "l": cycleABLoop(nil)
            case ".": stepFrameForward(nil)
            case ",": stepFrameBackward(nil)
            default: return false
            }
        }
        return true
    }

}
