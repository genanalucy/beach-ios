import SwiftUI

enum FacetKind: String, CaseIterable, Identifiable {
    case actor, studio, series, tag
    var id: String { rawValue }
    var title: String {
        switch self {
        case .actor: return "演员"
        case .studio: return "厂牌"
        case .series: return "系列"
        case .tag: return "标签"
        }
    }
    var icon: String {
        switch self {
        case .actor: return "person.2"
        case .studio: return "building.2"
        case .series: return "rectangle.stack"
        case .tag: return "tag"
        }
    }
}

struct BrowseFilms: View {
    @Environment(BeachSession.self) private var session
    let searchMode: Bool
    let facet: BeachFollow?
    let playlist: BeachPlaylist?
    private let title: String
    @State private var query = ""
    @State private var searching = false
    @State private var filters: DiscoverFilters
    @State private var smart: SmartPlaylist?
    @State private var dayRevision = 0
    @State private var showingFilters = false
    @State private var dock = DiscoverDockMotion()
    @State private var facets: DiscoverFacets?
    @State private var facetFailure: String?
    @State private var facetRequest: UUID?
    @State private var items: [Film] = []
    @State private var loadedKey: String?
    @State private var request: UUID?
    @State private var refreshRequest: UUID?
    @State private var offset = 0
    @State private var more = false
    @State private var failure: String?
    @State private var followError: String?
    @State private var changingFollow = false
    @State private var libraries: [EmbyLibrary] = []

    static let scopes = ["all": "全部影片", "favorite": "我的收藏", "later": "稍后看",
                         "unwatched": "未看过", "rated": "我的评分", "history": "观看历史"]

    init(searchMode: Bool = false, scope: String = "all",
         facet: BeachFollow? = nil, playlist: BeachPlaylist? = nil, smart: SmartPlaylist? = nil,
         initialFilters: DiscoverFilters? = nil) {
        self.searchMode = searchMode
        self.facet = facet
        self.playlist = playlist
        self.title = searchMode ? "搜索" : facet?.name ?? playlist?.name ??
            (scope == "all" ? "资料库" : Self.scopes[scope] ?? "资料库")
        let initialSort = scope == "history" ? "played" : (facet == nil ? "recent" : "release")
        _smart = State(initialValue: smart)
        _query = State(initialValue: smart?.query ?? "")
        _filters = State(initialValue: smart?.filters ?? initialFilters ?? DiscoverFilters(scope: scope, sort: initialSort))
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var idle: Bool { searchMode && term.isEmpty && filters == DiscoverFilters() }
    private var catalogRevision: Int { session.client.emby == nil ? 0 : session.revision }
    private var ruleRevision: String {
        // While the floating player runs, periodic progress writes must not reset pagination.
        let personal = smart != nil && session.playing == nil ? session.personalRevision : 0
        return "\(catalogRevision)/\(personal)/\(dayRevision)"
    }
    private var key: String { "\(filters)/\(term)/\(ruleRevision)" }
    private var arguments: [String: String] {
        filters.arguments(query: term, facet: facet, playlistID: playlist?.id)
    }
    private var facetArguments: [String: String] {
        arguments.filter { !["sort", "ascending", "seed"].contains($0.key) }
    }
    private var facetKey: [String: String] {
        var fields = facetArguments
        fields["revision"] = ruleRevision
        fields["idle"] = String(idle && !dock.expanded)
        return fields
    }

    var body: some View {
        GeometryReader { proxy in
            Group {
                if searchMode {
                    results.searchable(text: $query, isPresented: $searching,
                        placement: .navigationBarDrawer(displayMode: .always), prompt: "片名、编号或演员")
                        .onAppear { if term.isEmpty { searching = true } }
                } else {
                    results
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if smart == nil && (!idle || dock.expanded) && (playlist?.id ?? 0) >= 0 {
                    DiscoverDock(filters: $filters, motion: dock,
                                 facets: facets, lockedTag: facet?.kind == "tag",
                                 height: proxy.size.height, failure: facetFailure, retry: loadFacets,
                                 advanced: { showingFilters = true })
                }
            }
        }
        .beachBackground()
        .navigationTitle(smart?.name ?? title)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if filters.addedDays > 0 || filters.sort == "daily" { dayRevision += 1 }
        }
        .toolbar {
            if libraries.count > 1 && !searchMode && facet == nil && playlist == nil && smart == nil {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("临时选库", selection: Binding(get: { filters.library.key }, set: { id in
                            if let item = libraries.first(where: { $0.id == id }) {
                                filters.library = DiscoverOption(key: id, name: item.name)
                            } else { filters.library = .any }
                        })) {
                            Text("全部已选库").tag("")
                            ForEach(libraries) { item in Text(item.name).tag(item.id) }
                        }
                    } label: {
                        Label(filters.library.key.isEmpty ? "全部库" : filters.library.name, systemImage: "rectangle.stack")
                            .labelStyle(.titleAndIcon).lineLimit(1)
                    }
                }
            }
            if !searchMode && smart == nil {
                ToolbarItem(placement: .topBarTrailing) { SearchLink() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingFilters = true } label: {
                    if smart != nil {
                        Label("编辑智能片单", systemImage: "square.and.pencil")
                    } else {
                        Label("筛选和排序", systemImage: filters == DiscoverFilters() ?
                              "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                }
            }
        }
        .sheet(isPresented: $showingFilters) {
            DiscoverSheet(filters: filters, locked: facet, query: term, canSaveRule: playlist == nil, smart: smart) { values, saved in
                filters = values
                if smart != nil, let saved {
                    smart = saved
                    query = saved.query
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task(id: key) {
            guard !Task.isCancelled else { return }
            refreshRequest = nil
            if smart == nil && loadedKey == key && filters.scope == "all" && playlist == nil && !items.isEmpty { return }
            loadedKey = nil
            request = nil
            failure = nil
            offset = 0
            more = false
            guard !idle else { items = []; return }
            if searchMode {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await load(reset: true)
        }
        .task { if facet != nil { await refreshFollow() } }
        .task(id: catalogRevision) {
            guard let store = session.client.emby else { return }
            let revision = catalogRevision
            let selected = await store.selectedLibraries()
            guard !Task.isCancelled, revision == catalogRevision else { return }
            libraries = selected
            if smart == nil, !filters.library.key.isEmpty, !libraries.contains(where: { $0.id == filters.library.key }) {
                filters.library = .any
            }
        }
        .task(id: facetKey) {
            guard !Task.isCancelled else { return }
            facetRequest = nil
            facets = nil
            facetFailure = nil
            guard (!idle || dock.expanded), (playlist?.id ?? 0) >= 0 else { return }
            if searchMode {
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            }
            await loadFacets()
        }
    }

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if smart == nil && !searchMode && facet == nil && playlist == nil && title == "资料库" {
                    HStack {
                        ForEach(FacetKind.allCases) { kind in
                            NavigationLink { FacetList(kind: kind) } label: {
                                VStack(spacing: 8) {
                                    Image(systemName: kind.icon).font(.title3).frame(height: 26)
                                    Text(kind.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                }.frame(maxWidth: .infinity)
                            }
                        }
                    }.padding(.horizontal)
                }
                if let facet {
                    HStack {
                        if let kind = FacetKind(rawValue: facet.kind), kind == .actor || kind == .studio {
                            EntityIcon(kind: kind, name: facet.name, size: 76)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(facet.name).font(.headline).lineLimit(2)
                            if let facets {
                                Text("共 \(facets.total) 部影片").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        followControl(facet)
                    }.padding(.horizontal)
                }
                if !idle {
                    if facet == nil || filters.scope != "all" {
                        HStack {
                            Text(Self.scopes[filters.scope] ?? "").font(.headline)
                            if let facets { Text("\(facets.total) 部").font(.subheadline).foregroundStyle(.secondary) }
                        }.padding(.horizontal)
                    }
                    if let smart {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(smart.summary, systemImage: "sparkles")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if !filters.library.key.isEmpty && !libraries.contains(where: { $0.id == filters.library.key }) {
                                Text("当前未选择「\(filters.library.name)」媒体库。").font(.footnote)
                            }
                        }.padding(.horizontal)
                    } else if !filters.applied.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(filters.applied, id: \.field) { item in
                                    Button { filters.remove(item.field) } label: {
                                        HStack(spacing: 6) {
                                            Text(item.label)
                                            Image(systemName: "xmark").font(.caption2.bold())
                                        }.font(.caption.weight(.medium)).padding(8)
                                            .background(Color.beachAccent.opacity(0.12), in: Capsule())
                                            .frame(minHeight: 44).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("移除筛选，" + item.label)
                                }
                            }.padding(.horizontal)
                        }
                    }
                    if !items.isEmpty {
                        FilmGrid(films: items, showReleaseDate: filters.sort == "release")
                            .allowsHitTesting(loadedKey == key)
                            .accessibilityHidden(loadedKey != key)
                            .overlay(alignment: .top) {
                                if loadedKey != key { ProgressView().padding(8).background(.regularMaterial, in: Circle()) }
                            }
                    }
                    if let failure {
                        RetryStrip(message: failure) { await load(reset: !more) }
                    } else if more {
                        Button("加载更多") { Task { await load(reset: false) } }
                            .frame(maxWidth: .infinity).padding(.vertical)
                            .task(id: offset) { await load(reset: false) }
                    } else if items.isEmpty {
                        if request == nil && loadedKey == key {
                            ContentUnavailableView("没有匹配的影片", systemImage: "film")
                        } else { LoadingGrid() }
                    }
                }
            }.padding(.vertical)
        }
        .refreshable {
            guard !Task.isCancelled else { return }
            let token = UUID()
            let previous = key
            let previousFacets = facetRequest
            refreshRequest = token
            defer { if refreshRequest == token { refreshRequest = nil } }
            await session.synchronize()
            // A newer query or retry can finish while sync or the first page is suspended.
            if !Task.isCancelled, refreshRequest == token, previous == key, !idle {
                await load(reset: true, refresh: token)
                if refreshRequest == token, previous == key, previousFacets == facetRequest,
                   (playlist?.id ?? 0) >= 0 { await loadFacets() }
            }
            if !Task.isCancelled, facet != nil { await refreshFollow() }
        }
    }

    @ViewBuilder private func followControl(_ facet: BeachFollow) -> some View {
        if let followError {
            RetryStrip(message: followError) { await refreshFollow() }
        } else if let following = session.following {
            let selected = following.items.contains(facet)
            Button(selected ? "取消关注" : "关注", systemImage: selected ? "checkmark.circle" : "plus.circle") {
                changingFollow = true
                Task {
                    defer { changingFollow = false }
                    do { try await session.toggleFollow(facet.kind, facet.name) }
                    catch { self.followError = readableError(error) }
                }
            }.disabled(changingFollow).fixedSize().font(.subheadline)
        }
    }

    private func refreshFollow() async {
        do { try await session.refreshFollows(); followError = nil }
        catch { if !Task.isCancelled { followError = readableError(error) } }
    }

    private func loadFacets() async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        let requestedKey = facetKey
        facetRequest = token
        facetFailure = nil
        do {
            let value: DiscoverFacets = try await session.client.discover("-facets", params: facetArguments)
            guard !Task.isCancelled, facetRequest == token, requestedKey == facetKey else { return }
            facets = value
        } catch {
            guard !Task.isCancelled, facetRequest == token, requestedKey == facetKey else { return }
            facetFailure = readableError(error)
        }
    }

    private func load(reset: Bool, refresh: UUID? = nil) async {
        guard !Task.isCancelled, reset || (more && request == nil && loadedKey == key) else { return }
        if reset { refreshRequest = refresh }
        let token = UUID()
        let requestedKey = key
        let start = reset ? 0 : offset
        request = token
        failure = nil
        defer { if request == token { request = nil } }
        do {
            if let playlist, playlist.id < 0 {
                throw BeachError("片单待同步，当前仅显示已缓存的影片。")
            }
            var arguments = self.arguments
            arguments["offset"] = String(start)
            let page: LibraryPage = try await session.client.discover("-films", params: arguments)
            guard token == request, requestedKey == key, !Task.isCancelled else { return }
            let rows = await session.queue.overlay(page.items)
            guard token == request, requestedKey == key, !Task.isCancelled else { return }
            var list = reset ? [] : items
            var ids = Set(list.map(\.id))
            list += rows.filter { ids.insert($0.id).inserted }
            offset = start + page.items.count
            more = page.hasMore && !rows.isEmpty
            loadedKey = key
            items = list
        } catch {
            guard token == request, requestedKey == key, !Task.isCancelled else { return }
            if reset {
                var fallback: [Film] = []
                if let playlist {
                    let ids = Set(playlist.assetIDs)
                    let cached = await session.cache.recent()
                    guard token == request, requestedKey == key, !Task.isCancelled else { return }
                    fallback = await session.queue.overlay(cached.filter { ids.contains($0.id) })
                    guard token == request, requestedKey == key, !Task.isCancelled else { return }
                }
                items = fallback
                loadedKey = playlist == nil ? nil : requestedKey
                offset = 0
                more = false
            }
            failure = readableError(error)
        }
    }
}

struct FacetList: View {
    @Environment(BeachSession.self) private var session
    let kind: FacetKind
    var onPick: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var names: [String] = []
    @State private var query = ""
    @State private var offset = 0
    @State private var more = false
    @State private var failure: String?
    @State private var request: UUID?
    @State private var loadedTerm: String?
    private var loading: Bool { request != nil }

    var body: some View {
        List {
            ForEach(names, id: \.self) { name in
                if let onPick {
                    Button { onPick(name); dismiss() } label: { row(name) }
                } else {
                    NavigationLink { BrowseFilms(facet: BeachFollow(kind: kind.rawValue, name: name)) } label: { row(name) }
                }
            }
            if let failure {
                RetryStrip(message: failure) { await load(reset: names.isEmpty) }
            } else if more {
                Button("加载更多") { Task { await load(reset: false) } }
                    .disabled(loading)
            } else if loading || loadedTerm != query { ProgressView() }
            else if names.isEmpty { Text("没有匹配结果").foregroundStyle(.secondary) }
        }
        .beachBackground(grouped: true)
        .navigationTitle(kind.title)
        .searchable(text: $query, prompt: "搜索\(kind.title)")
        .task(id: query) {
            guard !Task.isCancelled else { return }
            request = nil
            if loadedTerm != query {
                names = []
                offset = 0
                more = false
                failure = nil
                loadedTerm = nil
            }
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await load(reset: true)
        }
    }

    private func row(_ name: String) -> some View {
        HStack {
            if kind == .actor || kind == .studio {
                EntityIcon(kind: kind, name: name, size: 36)
            }
            Text(name).foregroundStyle(.primary)
        }
    }

    private func load(reset: Bool) async {
        guard !Task.isCancelled, reset || (more && !loading && loadedTerm == query) else { return }
        let token = UUID()
        let start = reset ? 0 : offset
        let term = query
        request = token
        failure = nil
        defer { if request == token { request = nil } }
        do {
            let page = try await session.client.facets(search: term, offset: start)
            guard !Task.isCancelled, request == token, term == query else { return }
            let values: [String]
            switch kind {
            case .actor: values = page.actors
            case .studio: values = page.studios
            case .series: values = page.series
            case .tag: values = page.tags
            }
            if reset { names = [] }
            var seen = Set(names)
            names += values.filter { seen.insert($0).inserted }
            loadedTerm = term
            offset = start + 100
            more = page.hasMore && values.count == 100
        } catch {
            guard !Task.isCancelled, request == token, term == query else { return }
            if reset {
                names = []
                loadedTerm = nil
                offset = 0
                more = false
            }
            failure = readableError(error)
        }
    }
}
