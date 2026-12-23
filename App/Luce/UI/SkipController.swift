// Coordinates Skip Intro / Credits across three prioritized sources:
// Jellyfin / Emby server markers > embedded chapters > TheIntroDB online lookup.
// Mirrors NowPlaying / PlayerExtras so PlayerWindowController only keeps a few tiny call sites.

import Foundation

@MainActor
final class SkipController {
    static let autoHideSeconds: TimeInterval = 5

    private weak var owner: PlayerWindowController?
    private var skipper = SegmentSkipper()
    private var serverSegments: [MediaSegment] = []
    private var chapterSegments: [MediaSegment] = []
    private var onlineSegments: [MediaSegment] = []
    private var activeAction: SegmentSkipper.SkipAction?
    private var promptSegment: MediaSegment?
    private var promptShownAt: CFAbsoluteTime = 0
    private var loadToken = 0

    init(_ owner: PlayerWindowController) { self.owner = owner }

    func willOpen(url: URL) {
        guard Prefs.skipSegmentsOnline, url.isFileURL, let meta = owner?.libraryMetadata?(url) else { return }
        IntroDB.prefetch(tmdbID: meta.tmdbID, season: meta.season, episode: meta.episode, isMovie: meta.isMovie)
    }

    func didOpen(url: URL, demuxer d: Demuxer, duration: Double, audioOnly: Bool, canSeek: Bool) {
        didClose()
        guard !audioOnly, canSeek, duration > 0 else { return }

        if Prefs.skipSegmentsOnline, let nextMeta = owner?.nextTrackMetadata() {
            IntroDB.prefetch(tmdbID: nextMeta.tmdbID, season: nextMeta.season, episode: nextMeta.episode, isMovie: nextMeta.isMovie)
        }

        chapterSegments = MediaSegments.fromChapters(d.chapters, duration: duration)
        applyMerged()

        let token = loadToken
        let isRemote = RemotePlayback.shared.isRemote(url)
        let localMeta = isRemote ? nil : owner?.libraryMetadata?(url)
        guard isRemote || (Prefs.skipSegmentsOnline && localMeta != nil && missingIntroOrOutro()) else { return }

        Task { [weak self] in
            if isRemote {
                let res = await RemotePlayback.shared.mediaSegments(for: url, duration: duration)
                guard let self, self.loadToken == token else { return }
                if !res.segments.isEmpty {
                    self.serverSegments = res.segments
                    self.applyMerged()
                }
                if Prefs.skipSegmentsOnline, self.missingIntroOrOutro(), let tmdbID = res.tmdbID {
                    let online = await IntroDB.fetch(tmdbID: tmdbID, season: res.season, episode: res.episode,
                                                     isMovie: res.isMovie, duration: duration)
                    guard self.loadToken == token, !online.isEmpty else { return }
                    self.onlineSegments = online
                    self.applyMerged()
                }
            } else if let meta = localMeta {
                let online = await IntroDB.fetch(tmdbID: meta.tmdbID, season: meta.season, episode: meta.episode,
                                                 isMovie: meta.isMovie, duration: duration)
                guard let self, self.loadToken == token, !online.isEmpty else { return }
                self.onlineSegments = online
                self.applyMerged()
            }
        }
    }

    func didClose() {
        loadToken += 1
        skipper.reset()
        serverSegments = []
        chapterSegments = []
        onlineSegments = []
        activeAction = nil
        promptSegment = nil
        promptShownAt = 0
        owner?.playerView.setSkipPrompt(title: nil)
    }

    func tick() { refresh() }

    func refresh() {
        guard let o = owner, let e = o.engine, let d = o.demuxer, !d.audioOnly, e.canSeek else {
            activeAction = nil
            owner?.playerView.setSkipPrompt(title: nil)
            return
        }
        let eval = skipper.evaluate(time: e.currentTime, duration: e.duration, playing: e.playing,
                                    hasNext: o.hasNextTrack, loopActive: o.extras.loopActive,
                                    mode: Prefs.skipSegmentsMode)
        if let auto = eval.autoAction {
            perform(auto)
            return
        }
        activeAction = eval.prompt
        if let prompt = eval.prompt {
            if promptSegment != prompt.segment {
                promptSegment = prompt.segment
                promptShownAt = CFAbsoluteTimeGetCurrent()
            }
            let shouldShow = CFAbsoluteTimeGetCurrent() - promptShownAt < Self.autoHideSeconds
                || o.playerView.controlsAreVisible
                || o.playerView.isMouseOverSkipPrompt
            if shouldShow {
                let label = Self.buttonLabel(for: prompt)
                o.playerView.setSkipPrompt(title: label, toolTip: "\(label) (Tab)")
            } else {
                o.playerView.setSkipPrompt(title: nil)
            }
        } else {
            promptSegment = nil
            o.playerView.setSkipPrompt(title: nil)
        }
    }

    @discardableResult
    func triggerCurrent() -> Bool {
        guard let action = activeAction else { return false }
        perform(action)
        return true
    }

    private func missingIntroOrOutro() -> Bool {
        let merged = MediaSegments.merge(server: serverSegments, chapters: chapterSegments, online: onlineSegments)
        return !merged.contains(where: { $0.kind == .intro }) || !merged.contains(where: { $0.kind == .outro })
    }

    private func applyMerged() {
        skipper.setSegments(MediaSegments.merge(server: serverSegments, chapters: chapterSegments, online: onlineSegments))
        refresh()
    }

    private func perform(_ action: SegmentSkipper.SkipAction) {
        skipper.markSkipped(action.segment)
        activeAction = nil
        promptSegment = nil
        promptShownAt = 0
        owner?.playerView.setSkipPrompt(title: nil)
        switch action {
        case .seek(let target, let seg):
            owner?.engine?.seek(to: target)
            owner?.playerView.showToast(Self.toastLabel(for: seg.kind))
        case .playNext:
            owner?.playNext(nil)
        }
    }

    private static func buttonLabel(for action: SegmentSkipper.SkipAction) -> String {
        switch action {
        case .playNext: return String(localized: "下一集")
        case .seek(_, let seg):
            switch seg.kind {
            case .intro: return String(localized: "跳过片头")
            case .recap: return String(localized: "跳过前情")
            case .outro: return String(localized: "跳过片尾")
            case .preview: return String(localized: "跳过预告")
            }
        }
    }

    private static func toastLabel(for kind: MediaSegment.Kind) -> String {
        switch kind {
        case .intro: return String(localized: "已跳过片头")
        case .recap: return String(localized: "已跳过前情")
        case .outro: return String(localized: "已跳过片尾")
        case .preview: return String(localized: "已跳过预告")
        }
    }

    var testSummary: String {
        let o = owner
        let sources = skipper.segments.map { "\($0.kind.rawValue):\($0.source.rawValue)" }.joined(separator: ",")
        return String(format: "visible=%@ label=%@ segments=%d sources=%@ time=%.1f title=%@",
                      o?.playerView.skipPromptVisible == true ? "true" : "false",
                      o?.playerView.skipPromptLabel ?? "",
                      skipper.segments.count,
                      sources.isEmpty ? "-" : sources,
                      o?.engine?.currentTime ?? 0,
                      o?.window?.title ?? "")
    }
}
