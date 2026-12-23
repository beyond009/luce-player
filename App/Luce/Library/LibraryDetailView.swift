// Detail pages: film details (backdrop, overview, play buttons, file and specs) and the show page (backdrop, overview, seasons),
// and the "Rematch" window (search TMDB and pick a result, or unmatch to go back to the title from the file name).

import AppKit
import SwiftUI

// MARK: Backdrop

private func resumeProgressSuffix(_ item: MediaItem) -> String? {
    guard item.position > 0, !item.watched else { return nil }
    if let d = item.duration, d > 0 {
        return "· \(formatTime(item.position)) / \(formatTime(d))"
    }
    return "· \(formatTime(item.position))"
}

/// Backdrop image + gradient at the bottom, with the title over it
struct DetailHero<Content: View>: View {
    @ObservedObject var model: LibraryModel
    let source: (file: String?, remote: URL?)
    @ViewBuilder let content: Content
    @State private var image: NSImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(Color.gray.opacity(0.25))
                .overlay {
                    if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                }
                .frame(height: 360)
                .clipped()
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.15), .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                }
            content.padding(24).foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity)
        .task(id: (source.file ?? "") + (source.remote?.absoluteString ?? "")) {
            image = await ThumbCache.load(source, store: model.store)
        }
    }

    /// TMDB images at a larger size
    static func large(_ s: (file: String?, remote: URL?)) -> (file: String?, remote: URL?) {
        guard let r = s.remote, let h = r.host, TMDB.imageHosts.contains(h) else { return s }
        return (s.file, URL(string: r.absoluteString.replacingOccurrences(of: "/w780/", with: "/w1280/")))
    }
}

// MARK: Film details

struct MovieDetailView: View {
    @ObservedObject var model: LibraryModel
    let itemID: Int

    var body: some View {
        if let item = model.item(itemID) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    DetailHero(model: model, source: DetailHero<EmptyView>.large(model.cover(item))) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.title).font(.system(size: 34, weight: .bold)).shadow(radius: 6)
                            HStack(spacing: 8) {
                                Text(metaLine(item)).font(.title3).opacity(0.9)
                                Badges(item: item)
                            }
                            if let p = item.progress {
                                ProgressView(value: p).tint(.white).frame(width: 260)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 22) {
                        PlayButtons(model: model, item: item)
                        if let o = item.overview {
                            Text(o).font(.body).lineSpacing(4).frame(maxWidth: 760, alignment: .leading).textSelection(.enabled)
                        } else if !item.isRemote {
                            Text("没有简介。如果片名识别错了, 可以点“重新匹配”。").foregroundStyle(.secondary)
                        }
                        TechInfo(model: model, item: item)
                    }
                    .padding(24)
                }
            }
            .ignoresSafeArea(edges: .top)
            .navigationTitle(item.title)
        } else {
            Text("这部电影已经不在片库里了").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func metaLine(_ i: MediaItem) -> String {
        var p: [String] = []
        if let y = i.year { p.append(String(y)) }
        if let d = i.duration { p.append(formatMinutes(d)) }
        if i.watched { p.append(String(localized: "已看")) }
        else if i.progress != nil, let d = i.duration { p.append(String(localized: "剩 \(formatMinutes(d - i.position))")) }
        return p.joined(separator: " · ")
    }
}

/// Play / Play from start / Watched / Rematch
struct PlayButtons: View {
    @ObservedObject var model: LibraryModel
    let item: MediaItem
    /// Server items with more than one version (4K and 1080p files of one film)
    @State private var versions: [MediaServer.MediaVersion] = []
    var body: some View {
        HStack(spacing: 10) {
            Button { model.play(item) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                    Text(item.position > 0 ? String(localized: "继续播放") : String(localized: "播放"))
                    if let prog = resumeProgressSuffix(item) {
                        Text(prog).font(.callout.monospacedDigit()).opacity(0.85)
                    }
                }
                .padding(.horizontal, 8)
            }
            .controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            if versions.count > 1 {
                Picker("版本", selection: Binding(get: { model.versionChoice[item.id] ?? versions[0].id },
                                                  set: { model.versionChoice[item.id] = $0 })) {
                    ForEach(versions) { Text($0.label).tag($0.id) }
                }
                .labelsHidden().fixedSize().controlSize(.large).help("版本")
            }
            if item.position > 0 {
                Button("从头播放") { model.play(item, fromStart: true) }.controlSize(.large)
            }
            Button(item.watched ? String(localized: "标记为未看") : String(localized: "标记为已看")) { model.setWatched([item], !item.watched) }.controlSize(.large)
            if !item.isRemote {
                Button("重新匹配…") { model.rematchTarget = RematchTarget(items: [item]) }.controlSize(.large)
                Button { model.revealInFinder(item) } label: { Image(systemName: "folder") }
                    .controlSize(.large).help("在 Finder 中显示")
            }
        }
        .task(id: item.id) { versions = item.isRemote ? await model.versions(of: item) : [] }
    }
}

/// File and specs
struct TechInfo: View {
    @ObservedObject var model: LibraryModel
    let item: MediaItem
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row(String(localized: "文件"), item.fileName)
            if item.isRemote { row(String(localized: "来源"), model.folders.first { $0.id == item.folderID }.map { "\($0.name) (\($0.server?.kindName ?? ""))" }) }
            else { row(String(localized: "位置"), (item.path as NSString).deletingLastPathComponent) }
            if item.size > 0 { row(String(localized: "大小"), ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)) }
            row(String(localized: "视频"), [item.width.flatMap { w in item.height.map { "\(w)×\($0)" } }, item.codec?.uppercased()].compactMap { $0 }.joined(separator: " "))
            row("HDR", [item.hdr == "DV" ? String(localized: "杜比视界") : item.hdr, item.dvProfile].compactMap { $0 }.joined(separator: " "))
            row(String(localized: "音频"), item.audio)
            if let id = item.tmdbID { row("TMDB", "\(id)" + (item.parsedTitle.map { String(localized: "  (文件名: \($0))") } ?? "")) }
        }
        .font(.callout)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.gray.opacity(0.08)))
    }

    @ViewBuilder private func row(_ k: String, _ v: String?) -> some View {
        if let v, !v.isEmpty {
            GridRow {
                Text(k).foregroundStyle(.secondary)
                Text(v).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            }
        }
    }
}

// MARK: Show page

struct ShowView: View {
    @ObservedObject var model: LibraryModel
    let showID: String

    var body: some View {
        if let show = model.show(showID) {
            let any = show.episodes.first!
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    DetailHero(model: model, source: DetailHero<EmptyView>.large(model.cover(show.cover, series: true))) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(show.title).font(.system(size: 34, weight: .bold)).shadow(radius: 6)
                            Text(showMeta(show)).font(.title3).opacity(0.9)
                            if let p = showProgress(show) {
                                ProgressView(value: p).tint(.white).frame(width: 260)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(spacing: 10) {
                            if let next = show.nextUp ?? show.episodes.first(where: { !$0.watched }) {
                                Button { model.play(next) } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "play.fill")
                                        Text("\(next.position > 0 ? String(localized: "继续") : String(localized: "播放")) \(next.episodeLabel ?? "")")
                                        if let prog = resumeProgressSuffix(next) {
                                            Text(prog).font(.callout.monospacedDigit()).opacity(0.85)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                }
                                .controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                            }
                            if !any.isRemote {
                                Button("重新匹配…") { model.rematchTarget = RematchTarget(items: show.episodes) }.controlSize(.large)
                            }
                        }
                        if let o = any.overview {
                            Text(o).lineSpacing(4).frame(maxWidth: 760, alignment: .leading).textSelection(.enabled)
                        }
                        ForEach(show.seasons, id: \.self) { s in
                            let eps = show.episodes.filter { $0.season == s }
                            let watchedCount = eps.filter(\.watched).count
                            HStack {
                                Text(s == 0 ? String(localized: "特别篇") : String(localized: "第 \(s) 季")).font(.title2.bold())
                                Text(seasonMeta(count: eps.count, watched: watchedCount)).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .contextMenu { ItemMenu(model: model, items: eps) }
                            VStack(spacing: 0) {
                                ForEach(eps) { e in
                                    EpisodeRow(model: model, item: e)
                                    if e.id != eps.last?.id { Divider().padding(.horizontal, 8) }
                                }
                            }
                            .padding(.horizontal, -8)
                        }
                    }
                    .padding(24)
                }
            }
            .ignoresSafeArea(edges: .top)
            .navigationTitle(show.title)
            .task(id: show.id) {
                guard Prefs.skipSegmentsOnline,
                      let next = show.nextUp ?? show.episodes.first(where: { !$0.watched }),
                      !next.isRemote, let tmdbID = next.tmdbID else { return }
                IntroDB.prefetch(tmdbID: tmdbID, season: next.season, episode: next.episode, isMovie: false)
            }
        } else {
            Text("这部剧已经不在片库里了").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func showProgress(_ show: Show) -> Double? {
        guard !show.episodes.isEmpty, show.unwatched > 0 else { return nil }
        let sum = show.episodes.reduce(0.0) { $0 + ($1.watched ? 1.0 : ($1.progress ?? 0.0)) }
        let p = sum / Double(show.episodes.count)
        return p > 0 ? p : nil
    }

    private func seasonMeta(count: Int, watched: Int) -> String {
        let total = String(localized: "\(count) 集")
        if watched == count && count > 0 { return "\(total) · \(String(localized: "已看完"))" }
        if watched > 0 { return "\(total) · \(String(localized: "已看 \(watched) 集"))" }
        return total
    }

    private func showMeta(_ show: Show) -> String {
        var p: [String] = []
        if let y = show.year { p.append(String(y)) }
        let s = show.seasons.count
        p.append(s > 1 ? String(localized: "\(s) 季 \(show.episodes.count) 集") : String(localized: "\(show.episodes.count) 集"))
        if show.unwatched == 0 { p.append(String(localized: "已看完")) } else if show.unwatched < show.episodes.count { p.append(String(localized: "\(show.unwatched) 集没看")) }
        return p.joined(separator: " · ")
    }
}

// MARK: Rematch

struct RematchView: View {
    @ObservedObject var model: LibraryModel
    let target: RematchTarget
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var year = ""
    @State private var results: [TMDB.Match] = []
    @State private var searching = false
    @State private var applying = false
    @State private var error: String?
    @State private var selection: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.isShow ? String(localized: "重新匹配剧集") : String(localized: "重新匹配电影")).font(.title2.bold())
            Text(target.isShow ? String(localized: "这部剧的 \(target.items.count) 集会一起改。") : target.items[0].fileName)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            HStack {
                TextField("片名", text: $query).onSubmit(search)
                TextField("年份", text: $year).frame(width: 70).onSubmit(search)
                Button("搜索", action: search).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || searching)
            }
            ZStack {
                List(results, selection: $selection) { m in
                    ResultRow(model: model, match: m).tag(m.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { ids in
                    if let id = ids.first, let m = results.first(where: { $0.id == id }) { apply(m) }
                }
                if searching { ProgressView() }
                else if results.isEmpty { Text(error ?? String(localized: "没有结果, 换个片名试试 (中文、英文名都可以)")).foregroundStyle(.secondary) }
            }
            .frame(minHeight: 320)
            HStack {
                if target.items.contains(where: { $0.tmdbID != nil }) {
                    Button("取消匹配") { unmatch() }.help("恢复成文件名里的片名, 不再自动匹配")
                }
                if applying { ProgressView().controlSize(.small); Text("正在更新…").foregroundStyle(.secondary) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("使用这个") {
                    if let m = results.first(where: { $0.id == selection }) { apply(m) }
                }
                .keyboardShortcut(.defaultAction).disabled(selection == nil || applying)
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
        .onAppear {
            query = target.query
            year = target.year.map(String.init) ?? ""
            search()
        }
    }

    private func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        error = nil
        Task {
            do {
                results = try await TMDB.search(q, tv: target.isShow, year: Int(year.trimmingCharacters(in: .whitespaces)))
                selection = results.first?.id
            } catch {
                results = []
                self.error = error.localizedDescription
            }
            searching = false
        }
    }

    private func apply(_ m: TMDB.Match) {
        applying = true
        Task {
            let newShow = await model.rematch(target, to: m)
            applying = false
            dismiss()
            if let s = newShow { model.replaceCurrentShow(with: s) }
        }
    }

    private func unmatch() {
        if let s = model.unmatch(target) { model.replaceCurrentShow(with: s) }
        dismiss()
    }
}

/// Search result: poster + title + year + overview
struct ResultRow: View {
    @ObservedObject var model: LibraryModel
    let match: TMDB.Match
    @State private var poster: NSImage?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.2))
                .frame(width: 54, height: 80)
                .overlay { if let poster { Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill) } }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(match.title).font(.headline)
                    if let y = match.year { Text(String(y)).foregroundStyle(.secondary) }
                }
                if let o = match.originalTitle { Text(o).font(.callout).foregroundStyle(.secondary) }
                if let o = match.overview { Text(o).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .task(id: match.poster) {
            if let p = match.poster, let u = URL(string: p) { poster = await ThumbCache.loadRemote(u, store: model.store) }
        }
    }
}
