// Library window UI (SwiftUI): sidebar (Home / Movies / TV Shows / All Videos / each folder), poster grid or episode list on the right.
// Cards click for details and double-click to play; tables select on click and double-click to play; episode rows play on single click.
// Right-click: Play, Play from Start, Mark as Watched/Unwatched, Show in Finder.

import AppKit
import SwiftUI

struct LibraryRootView: View {
    @ObservedObject var model: LibraryModel
    @AppStorage("libraryPosters") private var posters = false

    var body: some View {
        NavigationSplitView {
            List(selection: $model.section) {
                Section("片库") {
                    Label("首页", systemImage: "house").tag(LibrarySection.home)
                    Label("电影", systemImage: "film").tag(LibrarySection.movies)
                    Label("剧集", systemImage: "tv").tag(LibrarySection.shows)
                    Label("全部视频", systemImage: "square.grid.2x2").tag(LibrarySection.all)
                }
                Section("服务器") {
                    ForEach(model.servers) { f in
                        HStack {
                            Label { HStack(spacing: 4) { Text(f.name); Text(f.server!.kindName).foregroundStyle(.secondary).font(.caption) } }
                                icon: { Image(systemName: "server.rack") }
                            if let e = model.serverErrors[f.id] {
                                Spacer()
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(e)
                            }
                        }
                        .help(model.serverErrors[f.id] ?? "\(f.server!.kindName) · \(f.server!.url) · \(f.server!.userName)")
                        .tag(LibrarySection.folder(f.id))
                        .contextMenu {
                            Button("重新同步") { model.rescan(f) }
                            Button("重新登录…") { model.showingLogin = true }
                            Divider()
                            Button("移除服务器…") { model.removeFolder(f) }
                        }
                    }
                    Button { model.showingLogin = true } label: { Label("连接服务器…", systemImage: "plus") }
                        .buttonStyle(.borderless)
                }
                Section("文件夹") {
                    ForEach(model.localFolders) { f in
                        Label(f.name, systemImage: f.remountURL != nil ? "externaldrive.connected.to.line.below" : "folder")
                            .help(f.remountURL ?? f.path)
                            .tag(LibrarySection.folder(f.id))
                            .contextMenu {
                                Button("重新扫描") { model.rescan(f) }
                                Button("在 Finder 中显示") { NSWorkspace.shared.open(URL(fileURLWithPath: f.path)) }
                                Divider()
                                Button("从片库移除…") { model.removeFolder(f) }
                            }
                    }
                    Button { model.addFolder() } label: { Label("添加文件夹…", systemImage: "plus") }
                        .buttonStyle(.borderless)
                    Button { model.showingShares = true } label: { Label("网络共享…", systemImage: "network") }
                        .buttonStyle(.borderless)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            NavigationStack(path: $model.navPath) {
                detail
                    .navigationDestination(for: String.self) { showID in ShowView(model: model, showID: showID) }
                    .navigationDestination(for: MovieRoute.self) { r in MovieDetailView(model: model, itemID: r.id) }
            }
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: String(localized: "搜索片名"))
        .sheet(isPresented: $model.showingLogin) { ServerLoginView(model: model) }
        .sheet(isPresented: $model.showingShares) { NetworkShareView(model: model) }
        .sheet(item: $model.rematchTarget) { t in RematchView(model: model, target: t) }
        .onChange(of: model.section) { model.navPath = NavigationPath() }   // Switching sections returns to the section's top page
        .toolbar {
            ToolbarItem(placement: .status) {
                if let s = model.status {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(s).foregroundStyle(.secondary).font(.callout) }
                }
            }
            ToolbarItem {
                Picker("显示方式", selection: $posters) {
                    Image(systemName: "rectangle.grid.2x2").tag(false).help("横图")
                    Image(systemName: "rectangle.portrait.on.rectangle.portrait").tag(true).help("海报")
                }
                .pickerStyle(.segmented)
                .help("横图 / 海报")
            }
            ToolbarItem {
                Button { model.rescan() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                    .help("重新扫描所有文件夹, 同步服务器")
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if model.folders.isEmpty {
            EmptyLibraryView(model: model)
        } else {
            switch model.section ?? .home {
            case .home: HomeView(model: model)
            case .movies: EntryGrid(model: model, title: String(localized: "电影"), entries: model.filteredMovies(in: nil).map { .movie($0) }, filters: true)
            case .shows: EntryGrid(model: model, title: String(localized: "剧集"), entries: model.filteredShows(in: nil).map { .show($0) }, filters: true)
            case .all: ItemList(model: model, title: String(localized: "全部视频"), items: model.allSorted)
            case .folder(let id):
                if let f = model.folders.first(where: { $0.id == id }), f.isServer { ServerHomeView(model: model, folder: f) }
                else { ItemList(model: model, title: model.folders.first { $0.id == id }?.name ?? "", items: model.items(inFolder: id)) }
            }
        }
    }
}

// MARK: Empty library

struct EmptyLibraryView: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "film.stack").font(.system(size: 56)).foregroundStyle(.secondary)
            Text("片库还是空的").font(.title2)
            Text("添加放电影或剧集的文件夹: 本机、外接硬盘, 或者 NAS 上的共享文件夹。\n片库会自动识别电影和剧集, 并记住每部片子看到哪里。\n也可以连接 Jellyfin 或 Emby 服务器。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("添加文件夹…") { model.addFolder() }.keyboardShortcut(.defaultAction)
                Button("连接网络共享…") { model.showingShares = true }
                Button("连接 Jellyfin / Emby…") { model.showingLogin = true }
            }
            .controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Home

struct HomeView: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                let cont = model.continueWatching
                if !cont.isEmpty {
                    Text("继续观看").font(.title2.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(cont) { item in
                                ItemCard(model: model, item: item, showEpisodeTitle: true).frame(width: 260)
                            }
                        }
                    }
                }
                Text("最近添加").font(.title2.bold())
                EntryGridContent(model: model, entries: model.recentlyAdded)
            }
            .padding(24)
        }
    }
}

// MARK: Filtering and sorting

struct FilterBar: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        HStack(spacing: 8) {
            if model.filtersActive {
                Button("清除筛选") { model.clearFilters() }.buttonStyle(.link).fixedSize()
            }
            menu(String(localized: "观看"), model.watchFilter.label, active: model.watchFilter != .all) {
                Picker("观看", selection: $model.watchFilter) { ForEach(WatchFilter.allCases) { Text($0.label).tag($0) } }.pickerStyle(.inline)
            }
            menu("HDR", model.hdrFilter.label, active: model.hdrFilter != .all) {
                Picker("HDR", selection: $model.hdrFilter) { ForEach(HDRFilter.allCases) { Text($0.label).tag($0) } }.pickerStyle(.inline)
            }
            menu(String(localized: "分辨率"), model.resolutionFilter.label, active: model.resolutionFilter != .all) {
                Picker("分辨率", selection: $model.resolutionFilter) { ForEach(ResolutionFilter.allCases) { Text($0.label).tag($0) } }.pickerStyle(.inline)
            }
            Menu {
                Picker("排序", selection: $model.sort) { ForEach(LibrarySort.allCases) { Text($0.label).tag($0) } }.pickerStyle(.inline)
            } label: { Label(model.sort.label, systemImage: "arrow.up.arrow.down") }
            .menuStyle(.borderlessButton).fixedSize()
        }
        .font(.callout)
    }

    /// Shows "Watched" when unfiltered, the selected value (highlighted) when filtered
    private func menu<C: View>(_ name: String, _ value: String, active: Bool, @ViewBuilder _ content: () -> C) -> some View {
        Menu { content() } label: { Text(active ? value : name) }
            .menuStyle(.borderlessButton).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(active ? Color.accentColor.opacity(0.2) : Color.gray.opacity(0.12)))
    }
}

struct EmptyResult: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        if !model.search.isEmpty { Text("没有找到“\(model.search)”").foregroundStyle(.secondary) }
        else if model.filtersActive {
            HStack { Text("没有符合筛选条件的内容").foregroundStyle(.secondary); Button("清除筛选") { model.clearFilters() }.buttonStyle(.link) }
        } else { Text("没有内容").foregroundStyle(.secondary) }
    }
}

// MARK: Server page: Continue Watching + Movies + TV Shows

struct ServerHomeView: View {
    @ObservedObject var model: LibraryModel
    let folder: LibraryFolder
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let e = model.serverErrors[folder.id] {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                let cont = model.continueWatching(in: folder.id)
                if !cont.isEmpty {
                    Text("继续观看").font(.title2.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(cont) { item in ItemCard(model: model, item: item, showEpisodeTitle: true).frame(width: 260) }
                        }
                    }
                }
                HStack { Spacer(); FilterBar(model: model) }
                let movies = model.filteredMovies(in: folder.id)
                if !movies.isEmpty {
                    Text("电影 · \(movies.count)").font(.title2.bold())
                    EntryGridContent(model: model, entries: movies.map { .movie($0) })
                }
                let shows = model.filteredShows(in: folder.id)
                if !shows.isEmpty {
                    Text("剧集 · \(shows.count)").font(.title2.bold())
                    EntryGridContent(model: model, entries: shows.map { .show($0) })
                }
                if movies.isEmpty && shows.isEmpty && model.status == nil { EmptyResult(model: model) }
            }
            .padding(24)
        }
        .navigationTitle(folder.name)
    }
}

// MARK: Grid

struct EntryGrid: View {
    @ObservedObject var model: LibraryModel
    let title: String
    let entries: [LibraryEntry]
    var filters = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(title) · \(entries.count)").font(.title2.bold())
                    Spacer()
                    if filters { FilterBar(model: model) }
                }
                if entries.isEmpty { EmptyResult(model: model) }
                EntryGridContent(model: model, entries: entries)
            }
            .padding(24)
        }
    }
}

struct EntryGridContent: View {
    @ObservedObject var model: LibraryModel
    let entries: [LibraryEntry]
    @AppStorage("libraryPosters") private var posters = false
    var body: some View {
        let col = posters ? GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 18, alignment: .top)
                          : GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)
        LazyVGrid(columns: [col], alignment: .leading, spacing: 22) {
            ForEach(entries) { e in
                switch e {
                case .movie(let m): ItemCard(model: model, item: m, showEpisodeTitle: false, poster: posters)
                case .show(let s): ShowCard(model: model, show: s, poster: posters)
                }
            }
        }
    }
}

/// Film / episode card: cover + progress bar + title + specs
struct ItemCard: View {
    @ObservedObject var model: LibraryModel
    let item: MediaItem
    let showEpisodeTitle: Bool
    var poster = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                ThumbView(source: poster ? model.posterSource(item) : model.cover(item), store: model.store, aspect: poster ? 2 / 3 : 16 / 9)
                if let p = item.progress {
                    GeometryReader { g in
                        Capsule().fill(.white.opacity(0.3)).frame(height: 4)
                            .overlay(alignment: .leading) { Capsule().fill(Color.accentColor).frame(width: g.size.width * p, height: 4) }
                    }
                    .frame(height: 4).padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if item.watched {
                    Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.white, Color.accentColor).padding(6)
                }
            }
            .overlay(alignment: .topLeading) { Badges(item: item).padding(6) }
            Text(showEpisodeTitle && item.kind == .episode ? "\(item.title) \(item.episodeLabel ?? "")" : item.title)
                .font(.headline).lineLimit(1)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.play(item) }
        .onTapGesture(count: 1) { model.open(item) }   // Click for details, double-click to play
        .contextMenu { ItemMenu(model: model, items: [item]) }
        .help(item.isRemote ? (item.episodeName ?? item.fileName) : item.path)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let y = item.year { parts.append(String(y)) }
        if let d = item.duration { parts.append(formatMinutes(d)) }
        if let p = item.progress, p > 0 { parts.append(String(localized: "剩 \(formatMinutes((item.duration ?? 0) - item.position))")) }
        if !item.probed { parts.append(String(localized: "正在读取…")) }
        if item.probeError != nil { parts.append(String(localized: "无法读取")) }
        return parts.joined(separator: " · ")
    }
}

struct ShowCard: View {
    @ObservedObject var model: LibraryModel
    let show: Show
    var poster = false
    var body: some View {
        NavigationLink(value: show.id) {
            VStack(alignment: .leading, spacing: 6) {
                ThumbView(source: poster ? model.posterSource(show.episodes.first { $0.poster != nil } ?? show.cover) : model.cover(show.cover, series: true),
                          store: model.store, aspect: poster ? 2 / 3 : 16 / 9)
                    .overlay(alignment: .topLeading) { if let b = show.badgeSource { Badges(item: b).padding(6) } }
                    .overlay(alignment: .topTrailing) {
                        if show.unwatched > 0 {
                            Text("\(show.unwatched)").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor)).foregroundStyle(.white).padding(6)
                        } else {
                            Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.white, Color.accentColor).padding(6)
                        }
                    }
                Text(show.title).font(.headline).lineLimit(1)
                Text(showSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var showSubtitle: String {
        var parts: [String] = []
        if let y = show.year { parts.append(String(y)) }
        let s = show.seasons.count
        parts.append(s > 1 ? String(localized: "\(s) 季 \(show.episodes.count) 集") : String(localized: "\(show.episodes.count) 集"))
        return parts.joined(separator: " · ")
    }
}

/// Spec badges: 4K, DV/HDR10/HLG
struct Badges: View {
    let item: MediaItem
    var body: some View {
        HStack(spacing: 4) {
            if let r = item.resolutionLabel, r == "4K" { badge(r, .black.opacity(0.65)) }
            switch item.hdr {
            case "DV": badge("DV", Palette.badgeDV)
            case "HDR10": badge("HDR10", Palette.badgeHDR10)
            case "HLG": badge("HLG", Palette.badgeHLG)
            default: EmptyView()
            }
        }
    }
    private func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(c))
    }
}

struct ItemMenu: View {
    @ObservedObject var model: LibraryModel
    let items: [MediaItem]
    var body: some View {
        if let first = items.first {
            Button(first.position > 0 ? String(localized: "继续播放") : String(localized: "播放")) { model.play(first) }
            if first.position > 0 { Button("从头播放") { model.play(first, fromStart: true) } }
            Divider()
        }
        if items.contains(where: { !$0.watched }) { Button("标记为已看") { model.setWatched(items, true) } }
        if items.contains(where: { $0.watched || $0.position > 0 }) { Button("标记为未看") { model.setWatched(items, false) } }
        if let first = items.first {
            Divider()
            Button(first.kind == .episode ? String(localized: "打开剧集页") : String(localized: "显示详情")) { model.open(first) }
            if !first.isRemote {
                Button(first.kind == .episode ? String(localized: "重新匹配这部剧…") : String(localized: "重新匹配…")) {
                    let all = first.kind == .episode ? (model.show(first.showKey)?.episodes ?? [first]) : [first]
                    model.rematchTarget = RematchTarget(items: all)
                }
                Button("在 Finder 中显示") { model.revealInFinder(first) }
            }
        }
    }
}

// MARK: Show page

struct EpisodeRow: View {
    @ObservedObject var model: LibraryModel
    let item: MediaItem
    @State private var hovering = false

    var body: some View {
        Button {
            model.play(item)
        } label: {
            HStack(spacing: 14) {
                ThumbView(source: model.cover(item), store: model.store).frame(width: 176)
                    .overlay {
                        if hovering {
                            Color.black.opacity(0.28)
                                .overlay {
                                    Image(systemName: "play.fill")
                                        .font(.title2)
                                        .foregroundStyle(.white)
                                        .shadow(radius: 4)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let p = item.progress, !item.watched {
                            GeometryReader { g in
                                Capsule().fill(.black.opacity(0.45)).frame(height: 4)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(Color.accentColor).frame(width: max(4, g.size.width * p), height: 4)
                                    }
                            }
                            .frame(height: 4)
                            .padding(6)
                        }
                    }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(item.episodeLabel ?? "").font(.headline.monospacedDigit())
                        if item.watched {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                        } else if item.position > 0 {
                            Image(systemName: "circle.lefthalf.filled").foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(item.episodeName ?? item.fileName).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if let o = item.episodeOverview {
                        Text(o).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(o)
                    }
                    HStack(spacing: 6) {
                        if let meta = episodeMeta {
                            Text(meta).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Badges(item: item)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(hovering ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            guard over != hovering else { return }
            hovering = over
            if over { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onDisappear {
            if hovering { hovering = false; NSCursor.pop() }
        }
        .contextMenu { ItemMenu(model: model, items: [item]) }
    }

    private var episodeMeta: String? {
        if !item.watched && item.position > 0 {
            if let d = item.duration, d > 0 {
                return "\(formatTime(item.position)) / \(formatTime(d)) · \(String(localized: "剩 \(formatMinutes(max(0, d - item.position)))"))"
            }
            return formatTime(item.position)
        }
        return item.duration.map(formatMinutes)
    }
}

// MARK: File list (all / one folder)

struct ItemList: View {
    @ObservedObject var model: LibraryModel
    let title: String
    let items: [MediaItem]
    @State private var selection = Set<MediaItem.ID>()

    var body: some View {
        Table(items, selection: $selection) {
            TableColumn(String(localized: "名称")) { i in
                HStack(spacing: 6) {
                    if i.watched { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) }
                    else if i.progress != nil { Image(systemName: "circle.lefthalf.filled").foregroundStyle(Color.accentColor) }
                    Text(i.kind == .episode ? "\(i.title) \(i.episodeLabel ?? "")" : i.title + (i.year.map { " (\($0))" } ?? ""))
                }
            }
            TableColumn(String(localized: "规格")) { i in
                Text([i.resolutionLabel, i.hdr == "SDR" ? nil : i.hdr, i.dvProfile, i.codec?.uppercased()].compactMap { $0 }.joined(separator: " "))
                    .foregroundStyle(.secondary)
            }.width(min: 120, ideal: 170)
            TableColumn(String(localized: "时长")) { i in Text(i.duration.map(formatMinutes) ?? "").foregroundStyle(.secondary) }.width(70)
            TableColumn(String(localized: "文件")) { i in Text(i.fileName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }
        .contextMenu(forSelectionType: MediaItem.ID.self) { ids in
            ItemMenu(model: model, items: items.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let i = items.first(where: { ids.contains($0.id) }) { model.play(i) }
        }
        .navigationTitle(title)
    }
}

// MARK: Cover images

/// Cover (16:9): local thumbnail file, or server image (downloaded and cached in thumbs/), loaded in the background
struct ThumbView: View {
    let source: (file: String?, remote: URL?)
    let store: LibraryStore
    var aspect: CGFloat = 16 / 9
    @State private var image: NSImage?
    private var key: String { (source.file ?? "") + "|" + (source.remote?.absoluteString ?? "") }   // Image changes after a TMDB match

    var body: some View {
        Rectangle().fill(Color.gray.opacity(0.18))
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "film").font(.largeTitle).foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .task(id: key) { image = await ThumbCache.load(source, store: store) }
    }
}

enum ThumbCache {
    private static let cache = NSCache<NSString, NSImage>()
    static func load(_ source: (file: String?, remote: URL?), store: LibraryStore) async -> NSImage? {
        // A network image is used first; if it cannot be downloaded (e.g. the TMDB image server is unreachable), fall back to the local thumbnail
        if let r = source.remote, let i = await loadRemote(r, store: store) { return i }
        guard let file = source.file else { return nil }
        if let i = cache.object(forKey: file as NSString) { return i }
        let url = store.thumbsDirectory.appendingPathComponent(file)
        let img = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        if let img { cache.setObject(img, forKey: file as NSString) }
        return img
    }
}

extension ThumbCache {
    /// Server images: the URL carries the image version (tag) so its content never changes; downloaded once into thumbs/
    static func loadRemote(_ url: URL, store: LibraryStore) async -> NSImage? {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.scheme = nil; c?.host = nil; c?.port = nil
        let name = "srv_" + String((c?.string ?? url.path).map { $0.isLetter || $0.isNumber ? $0 : "_" }.suffix(150)) + ".jpg"
        if let i = await load((name, nil), store: store) { return i }
        // From mainland China, TLS to image.tmdb.org fails now and then (differently each time): retry after a while and limit concurrent downloads
        await downloadSlots.acquire()
        defer { Task { await downloadSlots.release() } }
        // TMDB images: the two image hosts are tried in turn
        var candidates = [url]
        if let h = url.host, TMDB.imageHosts.contains(h), var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            candidates = TMDB.imageHosts.compactMap { c.host = $0; return c.url }
        }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000) }
            if Task.isCancelled { return nil }
            do {
                let (data, resp) = try await imageSession.data(from: candidates[attempt % candidates.count])
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 404 { return nil }
                guard code == 200, let img = NSImage(data: data) else { continue }
                try? data.write(to: store.thumbsDirectory.appendingPathComponent(name))
                return img
            } catch { continue }
        }
        return nil
    }

    private static let downloadSlots = AsyncSlots(6)
    private static let imageSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 12   // Don't wait 60 seconds when the connection is being interfered with
        return URLSession(configuration: c)
    }()
}

/// At most n at the same time
actor AsyncSlots {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ n: Int) { free = n }
    func acquire() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

func formatMinutes(_ s: Double) -> String {
    let m = Int((s / 60).rounded())
    return m >= 60 ? String(localized: "\(m / 60) 小时 \(m % 60) 分") : String(localized: "\(max(m, 1)) 分钟")
}

// MARK: Connecting to a server

struct ServerLoginView: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接 Jellyfin / Emby 服务器").font(.title2.bold())
            Text("服务器上的电影和剧集会出现在片库里, 播放原始文件 (不转码), 观看进度同步回服务器。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("地址", text: $address, prompt: Text("192.168.1.10:8096 或 https://media.example.com"))
                TextField("用户名", text: $user)
                SecureField("密码", text: $password)
            }
            .disabled(busy)
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small); Text("正在连接…").foregroundStyle(.secondary) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("连接") { connect() }.keyboardShortcut(.defaultAction)
                    .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty || user.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            do {
                try await model.addServer(address: address, user: user, password: password)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
