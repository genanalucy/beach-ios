import SwiftUI

struct FollowedLibrary: View {
    @Environment(BeachSession.self) private var session
    @State private var failure: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let failure { RetryStrip(message: failure, retry: load) }
                if let following = session.following {
                    if following.items.isEmpty {
                        ContentUnavailableView("还没有关注", systemImage: "person.2")
                    }
                    ForEach(FacetKind.allCases) { kind in
                        let followed = following.items.filter { $0.kind == kind.rawValue }
                        if !followed.isEmpty {
                            Section {
                                ForEach(followed, id: \.self) { item in
                                    NavigationLink { BrowseFilms(facet: item) } label: {
                                        HStack {
                                            Text(item.name).foregroundStyle(.primary)
                                            Spacer()
                                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                        }.padding(.horizontal).frame(minHeight: 40).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("取消关注", systemImage: "minus.circle") {
                                            Task {
                                                do { try await session.toggleFollow(item.kind, item.name) }
                                                catch { self.failure = readableError(error) }
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Label(kind.title, systemImage: kind.icon).font(.headline).padding(.horizontal)
                            }
                        }
                    }
                    if !following.recent.isEmpty {
                        Text("关注动态").font(.title3.bold()).padding(.horizontal)
                        FilmGrid(films: following.recent)
                    }
                } else if failure == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }.padding(.vertical)
        }
        .beachBackground()
        .navigationTitle("关注")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { SearchLink() } }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { try await session.refreshFollows(); failure = nil }
        catch { if !Task.isCancelled { failure = readableError(error) } }
    }
}

struct PersonalLibrary: View {
    @Environment(BeachSession.self) private var session
    @AppStorage("beach.home.heroMode") private var heroMode = "latest"
    @State private var summary: PersonalSummary?
    @State private var summaryError: String?

    var body: some View {
        List {
            Section {
                NavigationLink { ViewingStatistics() } label: {
                    ViewingPreview()
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 8))
                .listRowBackground(Color.clear)
            }
            Section {
                HStack(spacing: 4) {
                    historyLink("观看历史", summary?.history, scope: "all")
                    Divider()
                    historyLink("未看完", summary?.unfinished, scope: "unfinished")
                    Divider()
                    historyLink("已看完", summary?.completed, scope: "completed")
                }.buttonStyle(.plain).padding(.vertical, 6)
                if let summaryError { RetryStrip(message: summaryError, retry: load) }
            }
            Section("个人资料库") {
                NavigationLink { InboxView() } label: {
                    Label("磁力 / 临时导入", systemImage: "tray.and.arrow.down.fill")
                }
                NavigationLink { MomentsGallery() } label: {
                    Label("精彩时刻", systemImage: "bookmark.fill")
                }
                entry("我的收藏", "heart.fill", scope: "favorite", count: summary?.favorite)
                entry("稍后看", "clock.fill", scope: "later", count: summary?.later)
                entry("我的评分", "star.fill", scope: "rated", count: summary?.rated)
                NavigationLink { Playlists(film: nil) } label: {
                    counted("我的片单", "list.bullet.rectangle", summary?.playlists)
                }
                NavigationLink { FollowedLibrary() } label: {
                    counted("我的关注", "person.2.fill", summary?.following)
                }
                NavigationLink { RecommendationLibrary(hidden: true) } label: {
                    Label("不感兴趣", systemImage: "hand.thumbsdown")
                }
            }
            Section("设置") {
                NavigationLink { InboxSettingsView() } label: {
                    Label("临时导入服务", systemImage: "bolt.horizontal.circle")
                }
                if let store = session.client.emby {
                    NavigationLink { EmbyLibraries(store: store) } label: {
                        Label("Emby 媒体库", systemImage: "rectangle.stack")
                    }
                    NavigationLink { EmbySettings(store: store) } label: {
                        HStack {
                            Label("媒体服务器", systemImage: "server.rack")
                            Spacer()
                            Text(store.account.username).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                } else {
                    NavigationLink { EmbyEntry() } label: {
                        Label("连接 Emby", systemImage: "play.rectangle.on.rectangle")
                    }
                }
                BeachBackgroundPicker()
                Picker("首页滚动海报", selection: $heroMode) {
                    Text("最新入库").tag("latest")
                    Text("随机").tag("random")
                }
                NavigationLink { PlayerSettings() } label: {
                    Label("播放器设置", systemImage: "slider.horizontal.3")
                }
                NavigationLink { MobileAISettings() } label: {
                    Label("AI 服务设置", systemImage: "sparkles")
                }
                if let store = session.client.emby {
                    NavigationLink { PersonalBackupView(store: store) } label: {
                        Label("数据备份与恢复", systemImage: "externaldrive")
                    }
                }
                Button { Task { await session.refresh(); await load() } } label: {
                        HStack {
                            Label("同步个人记录", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if session.syncing { ProgressView() }
                            else if session.pending > 0 { Text("\(session.pending) 条待同步").foregroundStyle(.secondary) }
                            else { Text("立即同步").foregroundStyle(.secondary) }
                        }
                    }.disabled(session.syncing)
                if let error = session.syncError { Text(error).font(.footnote).foregroundStyle(.secondary) }
                if session.conflicts > 0 {
                    Button { session.conflicts = 0 } label: {
                        HStack {
                            Text("\(session.conflicts) 处冲突已采用服务器记录").font(.subheadline)
                            Spacer()
                            Image(systemName: "xmark.circle")
                        }
                    }
                }
            }
            Section {
                NavigationLink { RecentFilms() } label: { Label("最近浏览", systemImage: "clock.arrow.circlepath") }
                NavigationLink { CacheManagement() } label: {
                    Label("清除缓存", systemImage: "internaldrive")
                }
            }
            BeachSupportSection()
        }
        .beachBackground(grouped: true)
        .navigationTitle("我的")
        .task(id: session.personalRevision) { await load() }
        .refreshable { await session.refresh(); await load() }
        .toolbar { ToolbarItem(placement: .topBarTrailing) { SearchLink() } }
    }

    private func historyLink(_ label: String, _ count: Int?, scope: String) -> some View {
        NavigationLink { WatchHistory(scope: scope) } label: {
            VStack(spacing: 5) {
                Text(count.map { $0.formatted() } ?? "—").font(.title2.bold()).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.borderless).tint(.primary)
    }

    private func counted(_ title: String, _ icon: String, _ count: Int?) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            if let count { Text(count.formatted()).foregroundStyle(.secondary).monospacedDigit() }
        }
    }

    private func entry(_ title: String, _ icon: String, scope: String, count: Int?) -> some View {
        NavigationLink { BrowseFilms(scope: scope) } label: { counted(title, icon, count) }
    }

    private func load() async {
        do {
            let value = try await session.client.personal()
            guard !Task.isCancelled else { return }
            summary = value
            summaryError = nil
        } catch { if !Task.isCancelled { summaryError = readableError(error) } }
    }
}

private struct RecentFilms: View {
    @Environment(BeachSession.self) private var session
    @State private var rows: [Film] = []

    var body: some View {
        ScrollView {
            if rows.isEmpty { ContentUnavailableView("暂无浏览记录", systemImage: "clock") }
            else { FilmGrid(films: rows).padding(.vertical) }
        }
        .beachBackground()
        .navigationTitle("最近浏览")
        .task {
            let recent = await session.cache.recent()
            rows = await session.queue.overlay(recent)
        }
    }
}

extension SmartPlaylist {
    @MainActor var summary: String {
        var labels = [String]()
        if !query.isEmpty { labels.append("搜索「\(query)」") }
        if filters.scope != "all", let scope = BrowseFilms.scopes[filters.scope] { labels.append(scope) }
        labels.append(contentsOf: filters.applied.map(\.label))
        if labels.isEmpty { labels.append("全部影片") }
        if let sort = DiscoverFilters.sortNames[filters.sort] { labels.append(sort) }
        return labels.joined(separator: " · ")
    }
}

struct Playlists: View {
    @Environment(BeachSession.self) private var session
    let film: Film?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var renaming: BeachPlaylist?
    @State private var removing: BeachPlaylist?
    @State private var loading = true
    @State private var query = ""
    @State private var saving = false
    @State private var smartLists: [SmartPlaylist] = []
    @State private var editingSmart: SmartPlaylist?
    @State private var deletingSmart: SmartPlaylist?

    private var smartMatches: [SmartPlaylist] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return smartLists.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
    }

    private var matches: [BeachPlaylist] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.playlists.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
    }

    var body: some View {
        List {
            if let loadError { RetryStrip(message: loadError, retry: load) }
            if let saveError { Text(saveError).foregroundStyle(.red) }
            Button("新建片单", systemImage: "plus") {
                draft = query.trimmingCharacters(in: .whitespacesAndNewlines)
                renaming = nil
                editing = true
            }
            .disabled(saving)
            if film == nil, session.client.emby != nil {
                Button("新建智能片单", systemImage: "sparkles") {
                    editingSmart = SmartPlaylist(name: query)
                }
                ForEach(smartMatches) { list in
                    NavigationLink { BrowseFilms(smart: list) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles").font(.title2).foregroundStyle(Color.beachAccent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(list.name).font(.body.weight(.medium)).lineLimit(2)
                                Text(list.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }.frame(minHeight: 48)
                    }
                    .swipeActions(allowsFullSwipe: false) { smartActions(list) }
                    .contextMenu { smartActions(list) }
                }
            }
            ForEach(matches) { list in
                if let film {
                    let inList = list.assetIDs.contains(film.id)
                    Button {
                        var changed = list
                        if inList { changed.assetIDs.removeAll { $0 == film.id } }
                        else { changed.assetIDs.append(film.id) }
                        save(changed)
                    } label: {
                        playlistLabel(list)
                            .overlay(alignment: .trailing) {
                                Image(systemName: inList ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(inList ? Color.beachAccent : .secondary)
                            }
                    }.disabled(saving)
                    .accessibilityValue(inList ? "已加入" : "未加入")
                } else {
                    NavigationLink { PlaylistDetail(listID: list.id) } label: { playlistLabel(list) }
                        .swipeActions(allowsFullSwipe: false) { actions(list) }
                        .contextMenu { actions(list) }
                        .disabled(saving)
                }
            }
            if loading && session.playlists.isEmpty { ProgressView() }
            else if matches.isEmpty && smartMatches.isEmpty && loadError == nil {
                ContentUnavailableView(query.isEmpty ? "还没有片单" : "没有匹配的片单", systemImage: "text.badge.plus")
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle(film == nil ? "片单" : "加入片单")
        .searchable(text: $query, prompt: "搜索片单")
        .task { await load() }
        .task(id: session.personalRevision) {
            if film == nil, let store = session.client.emby { smartLists = await store.smartPlaylists }
        }
        .refreshable { await load() }
        .sheet(item: $editingSmart) { list in
            DiscoverSheet(filters: list.filters, locked: nil, smart: list) { _, _ in query = "" }
        }
        .confirmationDialog("删除智能片单？", isPresented: Binding(
            get: { deletingSmart != nil }, set: { if !$0 { deletingSmart = nil } }
        ), titleVisibility: .visible, presenting: deletingSmart) { item in
            Button("删除「\(item.name)」", role: .destructive) {
                guard let store = session.client.emby else { return }
                Task {
                    do {
                        try await store.saveSmartPlaylist(item, delete: true)
                        session.personalRevision += 1
                        saveError = nil
                    } catch { saveError = "删除失败，请重试。" }
                }
            }
        } message: { _ in Text("只删除筛选规则，保留资料库中的所有影片。") }
        .alert(renaming == nil ? "新建片单" : "重命名片单", isPresented: $editing) {
            TextField("片单名称", text: $draft)
            Button("保存") {
                var list = renaming ?? BeachPlaylist(name: draft, assetIDs: film.map { [$0.id] } ?? [])
                list.name = draft
                save(list)
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除片单？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { item in
            Button("删除「\(item.name)」", role: .destructive) { save(item, delete: true) }
        } message: { _ in Text("只删除片单，保留资料库中的所有影片。") }
    }

    @ViewBuilder private func smartActions(_ list: SmartPlaylist) -> some View {
        Button("删除", systemImage: "trash", role: .destructive) { deletingSmart = list }
        Button("编辑", systemImage: "pencil") { editingSmart = list }.tint(.blue)
    }

    private func playlistLabel(_ list: BeachPlaylist) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.stack.fill").font(.title2).foregroundStyle(Color.beachAccent)
            VStack(alignment: .leading, spacing: 4) {
                Text(list.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                Text("\(list.assetIDs.count) 部" + (list.id < 0 ? " · 待同步" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: film == nil ? 0 : 28)
        }
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func actions(_ list: BeachPlaylist) -> some View {
        Button("删除", systemImage: "trash", role: .destructive) { removing = list }
        Button("重命名", systemImage: "pencil") {
            renaming = list
            draft = list.name
            editing = true
        }.tint(.blue)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do { try await session.loadPlaylists(); loadError = nil }
        catch { if !Task.isCancelled { loadError = readableError(error) } }
    }

    private func save(_ item: BeachPlaylist, delete: Bool = false) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                var change = item
                change.id = session.resolvePlaylistID(item.id)
                if let latest = session.playlists.first(where: { $0.id == change.id }),
                   item.id < 0 && change.id > 0 {
                    change.version = latest.version
                    if film == nil { change.assetIDs = latest.assetIDs }
                }
                try await session.save(change, delete: delete)
                if item.id == 0 || renaming != nil { query = "" }
                saveError = nil
            }
            catch { saveError = readableError(error) }
        }
    }
}
