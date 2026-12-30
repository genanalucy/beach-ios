import SwiftUI

struct NativeCatalog: View {
    @Environment(BeachSession.self) private var session

    var body: some View {
        AccountCatalog(namespace: session.videoNamespace).id(ObjectIdentifier(session))
    }
}

private struct AccountCatalog: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let namespace: String
    @State private var layout: HomeLayout
    @State private var editing = false
    @State private var changing = false
    @State private var seed = 0
    @State private var showTop = false
    private enum Anchor: Hashable { case top }

    init(namespace: String) {
        self.namespace = namespace
        _layout = State(initialValue: HomeLayout.load(namespace: namespace))
    }

    var body: some View {
        ScrollViewReader { proxy in
            catalog.toolbar {
                if showTop {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                proxy.scrollTo(Anchor.top, anchor: .top)
                            }
                        } label: {
                            Label("返回首页顶部", systemImage: "arrow.up.to.line")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("编辑首页", systemImage: "slider.horizontal.3") { editing = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink { BeachAssistant() } label: {
                        Label("AI 助手", systemImage: "sparkles")
                    }
                }
            }
        }
        .sheet(isPresented: $editing) {
            HomeEditor(layout: layout) { updated in
                guard session.videoNamespace == namespace else { return }
                updated.save(namespace: namespace)
                layout = updated
            }
        }
        .onChange(of: session.revision) { _, _ in seed = 0 }
        .refreshable { await session.refresh() }
    }

    private var catalog: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 1).id(Anchor.top)
                    .onAppear { showTop = false }
                    .onDisappear { showTop = true }
                if layout.visible.isEmpty {
                    ContentUnavailableView {
                        Label("首页板块已隐藏", systemImage: "rectangle.stack")
                    } description: {
                        Text("当前账号未显示任何板块。")
                    } actions: {
                        Button("编辑首页") { editing = true }
                    }
                } else {
                    if !immersiveHero, let message = session.homeError {
                        RetryStrip(message: message) { await session.refresh() }.padding(.bottom)
                    }
                    if !immersiveHero, session.indexingEmby {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在更新 Emby 媒体库").font(.caption).foregroundStyle(.secondary)
                        }.padding([.horizontal, .bottom])
                    }
                    ForEach(layout.visible) { row in
                        section(row).padding(.bottom, 20)
                    }
                    if immersiveHero {
                        if let message = session.homeError {
                            RetryStrip(message: message) { await session.refresh() }.padding(.bottom)
                        }
                        if session.indexingEmby {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在更新 Emby 媒体库").font(.caption).foregroundStyle(.secondary)
                            }.padding([.horizontal, .bottom])
                        }
                    }
                    if session.home == nil && layout.visible.contains(where: { $0.id.defaultSource != nil }) {
                        if session.homeError == nil {
                            LoadingGrid()
                        } else {
                            Button("服务器设置") { session.editingServer = true }.frame(maxWidth: .infinity)
                        }
                    }
                }
            }.padding(.top, layout.visible.first?.id == .hero ? 0 : 12)
        }
        .beachBackground()
        .ignoresSafeArea(edges: immersiveHero ? .top : [])
        .navigationTitle(immersiveHero && !showTop ? "" : "Beach")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(immersiveHero && !showTop ? .hidden : .automatic, for: .navigationBar)
        .toolbarColorScheme(immersiveHero && !showTop ? .dark : nil, for: .navigationBar)
    }

    private var immersiveHero: Bool { layout.visible.first?.id == .hero && session.home != nil }

    @ViewBuilder
    private func section(_ row: HomeLayout.Row) -> some View {
        switch row.id {
        case .search:
            NavigationLink {
                BrowseFilms(searchMode: true)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    Text("搜索片名、番号、演员").multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(minHeight: 46)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal)
        case .shortcuts:
            CatalogShortcuts(seed: seed)
        case .hero:
            if let home = session.home {
                HomeFilms(row: row, home: home, seed: seed, changing: changing, shuffle: shuffle, immersiveTop: immersiveHero)
                    .id(row)
            }
        case .walls:
            if session.home != nil { DiscoverWalls() }
        case .continuing, .recent, .recommended:
            if let home = session.home {
                HomeFilms(row: row, home: home, seed: seed, changing: changing, shuffle: shuffle, immersiveTop: false)
                    .id(row)
            }
        }
    }

    private func shuffle() async {
        changing = true
        defer { changing = false }
        let next = Int.random(in: 1...1_000_000)
        let revision = session.revision
        do {
            let page = try await session.client.recommendations(hidden: false, seed: next, offset: 0)
            let items = await session.queue.overlay(page.items)
            guard revision == session.revision, !items.isEmpty else { return }
            seed = next
            session.home?.recommended = items
            if let home = session.home { await session.cache.writeHome(home) }
        } catch { session.notice = readableError(error) }
    }
}

private struct CatalogShortcuts: View {
    let seed: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            links.padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                links.fixedSize(horizontal: true, vertical: false).padding(.horizontal)
            }
        }.buttonStyle(.plain)
    }

    private var links: some View {
        HStack(spacing: 12) {
            NavigationLink { WatchHistory() } label: {
                shortcut("观看历史", "clock.arrow.circlepath")
            }
            NavigationLink { BrowseFilms(scope: "favorite") } label: {
                shortcut("我的收藏", "heart.fill")
            }
            NavigationLink { BrowseFilms(scope: "later") } label: {
                shortcut("稍后看", "bookmark.fill")
            }
            NavigationLink { RecommendationLibrary(hidden: false, initialSeed: seed) } label: {
                shortcut("为你推荐", "sparkles.rectangle.stack.fill")
            }
        }
    }

    private func shortcut(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title3.weight(.medium))
                .foregroundStyle(Color.beachAccent).accessibilityHidden(true)
            Text(title).font(.footnote.weight(.medium)).fixedSize()
        }
        .frame(minWidth: 56, maxWidth: .infinity, minHeight: 48)
        .contentShape(Rectangle())
    }
}

struct SearchLink: View {
    var body: some View {
        NavigationLink { BrowseFilms(searchMode: true) } label: {
            Label("搜索影片", systemImage: "magnifyingglass")
        }
    }
}

struct RetryStrip: View {
    let message: String
    let retry: () async -> Void
    @State private var working = false

    var body: some View {
        HStack {
            Text(message).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Button("重试") {
                working = true
                Task { await retry(); working = false }
            }.disabled(working).fixedSize()
        }.padding(.horizontal)
    }
}

private struct HomeFilms: View {
    @Environment(BeachSession.self) private var session
    let row: HomeLayout.Row
    let home: BeachHome
    let seed: Int
    let changing: Bool
    let shuffle: () async -> Void
    let immersiveTop: Bool
    @State private var queried: [Film]?
    @State private var libraryName: String?
    @State private var failure: String?
    @State private var attempt = 0

    private var needsQuery: Bool {
        row.needsQuery || row.usesIndex(emby: session.client.emby != nil)
    }

    private var queryKey: String {
        guard needsQuery else { return "" }
        return "\(session.historyRevision)/\(row.source == .recommended ? seed : 0)/\(attempt)"
    }

    private var items: [Film]? {
        if needsQuery { return queried }
        let films: [Film]
        switch row.source {
        case .continuing: films = home.continuing
        case .recent: films = home.recent
        case .recommended: films = home.recommended
        case .favorite, .later: return nil
        }
        return row.preview(row.sort.order(films))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if row.id != .hero { header }
            if let failure {
                RetryStrip(message: failure) { attempt += 1 }
            } else if let items {
                if items.isEmpty {
                    if row.id == .hero { EmptyView() } else {
                    Text("暂无\(row.source.title)影片").font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
                    }
                } else if row.id == .hero {
                    HomeHeroBanner(items: items, row: row, libraryName: libraryName,
                                   destination: AnyView(destination), changing: changing,
                                   shuffle: shuffle, immersiveTop: immersiveTop)
                } else if row.id == .continuing {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(items) { film in
                                FilmCard(film: film, wide: true, recommendation: row.source == .recommended)
                                    .frame(width: 232)
                            }
                        }.scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                } else {
                    FilmGrid(films: items, recommendation: row.source == .recommended, home: true)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task(id: queryKey) { await load() }
    }

    private var header: some View {
        HStack {
            NavigationLink {
                destination
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.source.title).font(.title3.bold())
                        if let libraryName {
                            Text(libraryName).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if row.source != .recommended {
                        Spacer(minLength: 4)
                        Text("全部").font(.subheadline).foregroundStyle(Color.beachAccent)
                    }
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            if row.source == .recommended {
                Spacer(minLength: 6)
                if changing { ProgressView() }
                Button("换一批", systemImage: "shuffle") { Task { await shuffle() } }
                    .font(.subheadline).disabled(changing)
            }
        }.padding(.horizontal)
    }

    @ViewBuilder
    private var destination: some View {
        if row.usesIndex(emby: session.client.emby != nil) {
            HomeLibrary(row: row, seed: seed)
        } else {
            switch row.source {
            case .continuing: WatchHistory(scope: "unfinished")
            case .recommended: RecommendationLibrary(hidden: false, initialSeed: seed)
            case .favorite, .later, .recent:
                BrowseFilms(scope: row.source.scope, initialFilters: row.browseFilters)
            }
        }
    }

    private func load() async {
        guard needsQuery else { return }
        failure = nil
        do {
            let films: [Film]
            if let store = session.client.emby {
                let libraries = await store.selectedLibraries()
                let name = libraries.first { $0.id == row.libraryID }?.name
                films = try await store.homeFilms(row, seed: seed)
                try Task.checkCancellation()
                libraryName = name
            } else {
                guard !row.usesLibrary else { throw BeachError("当前媒体库不可用") }
                let page: LibraryPage = try await session.client.discover("-films", params: row.arguments)
                let overlay = await session.queue.overlay(page.items)
                switch row.source {
                case .favorite: films = overlay.filter { $0.state.favorite }
                case .later: films = overlay.filter { $0.state.later }
                default: films = overlay
                }
            }
            try Task.checkCancellation()
            queried = row.preview(films)
        } catch {
            if !Task.isCancelled { failure = readableError(error) }
        }
    }
}

private struct HomeLibrary: View {
    @Environment(BeachSession.self) private var session
    let row: HomeLayout.Row
    let seed: Int
    @State private var films: [Film]?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            if let failure {
                RetryStrip(message: failure, retry: load)
            } else if let films {
                if films.isEmpty {
                    ContentUnavailableView("暂无影片", systemImage: "film")
                } else {
                    FilmGrid(films: films, recommendation: row.source == .recommended)
                }
            } else { LoadingGrid() }
        }
        .beachBackground()
        .navigationTitle(row.source.title)
        .task(id: session.historyRevision) { await load() }
    }

    private func load() async {
        failure = nil
        do {
            guard let store = session.client.emby else { throw BeachError("当前媒体库不可用") }
            let results = try await store.homeFilms(row, seed: seed)
            try Task.checkCancellation()
            films = results
        } catch {
            if !Task.isCancelled { failure = readableError(error) }
        }
    }
}

private let posterColumns = [GridItem(.adaptive(minimum: 98, maximum: 160), spacing: 12)]

struct FilmGrid: View {
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    let films: [Film]
    var recommendation = false
    var hidden = false
    var showReleaseDate = false
    var home = false

    private var columns: [GridItem] {
        guard home, widthClass == .compact else { return posterColumns }
        let count = typeSize.isAccessibilitySize ? (typeSize >= .accessibility3 ? 1 : 2) : 3
        return Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: count)
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
            ForEach(films) { film in
                FilmCard(film: film, recommendation: recommendation, hidden: hidden,
                         showReleaseDate: showReleaseDate, showCode: home)
            }
        }.padding(.horizontal)
    }
}

struct LoadingGrid: View {
    var body: some View {
        LazyVGrid(columns: posterColumns, spacing: 18) {
            ForEach(0..<6, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 8).fill(.quaternary).aspectRatio(2 / 3, contentMode: .fit)
            }
        }.padding(.horizontal).accessibilityHidden(true)
    }
}

private struct FilmCard: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    var wide = false
    var recommendation = false
    var hidden = false
    var showReleaseDate = false
    var showCode = false

    var body: some View {
        let item = session.displayed(film)
        NavigationLink {
            FilmDetail(initial: item)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                cover(item)
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .lineLimit(wide ? 1 : 2, reservesSpace: true)
                if showCode, let code = CatalogPresentation.subtitle(code: item.code, title: item.title) {
                    Text(code).font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.beachAccent).lineLimit(1)
                }
                if showReleaseDate {
                    Text(film.releaseDate.flatMap { $0.isEmpty ? nil : String($0.prefix(10)) } ?? "日期未标注")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                if recommendation, !hidden, let reason = film.recommendationReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if item.playable {
                Button { session.playing = item } label: {
                    Image(systemName: "play.fill").font(.caption.bold())
                        .foregroundStyle(.white).frame(width: 29, height: 29)
                        .background(.black.opacity(0.56), in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("播放 \(item.title)")
            }
        }
        .contextMenu {
            if recommendation {
                Button(hidden ? "恢复推荐" : "不感兴趣", systemImage: hidden ? "arrow.uturn.backward" : "hand.thumbsdown") {
                    Task { await session.setHidden(!hidden, film: item) }
                }
            }
            Button(item.state.favorite ? "取消收藏" : "收藏", systemImage: "heart") {
                Task { await session.edit(.favorite(!item.state.favorite), for: item) }
            }
            Button(item.state.later ? "移出稍后看" : "稍后看", systemImage: "clock") {
                Task { await session.edit(.later(!item.state.later), for: item) }
            }
            if item.state.position > 0 {
                Button("清除进度", systemImage: "arrow.counterclockwise") {
                    Task { await session.edit(.progress(position: 0, duration: item.state.duration), for: item) }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if recommendation {
                Menu {
                    Button(hidden ? "恢复推荐" : "不感兴趣", systemImage: hidden ? "arrow.uturn.backward" : "hand.thumbsdown") {
                        Task { await session.setHidden(!hidden, film: item) }
                    }
                    Button(item.state.later ? "移出稍后看" : "稍后看", systemImage: "clock") {
                        Task { await session.edit(.later(!item.state.later), for: item) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.subheadline.bold())
                        .foregroundStyle(.white).frame(width: 29, height: 29)
                        .background(.black.opacity(0.56), in: Circle()).frame(width: 44, height: 44)
                }.accessibilityLabel("推荐选项")
            }
        }
    }

    private func cover(_ item: Film) -> some View {
        Rectangle().fill(.quaternary)
            .aspectRatio(wide ? 3 / 2 : 2 / 3, contentMode: .fit)
            .overlay {
                Poster(client: session.client, cache: session.cache, film: item, landscape: wide)
                    .id(wide && session.client.emby != nil && session.revision == 0)
            }
            .overlay(alignment: .topLeading) {
                if item.state.favorite && !recommendation {
                    Image(systemName: "heart.fill").font(.caption)
                        .foregroundStyle(.pink).padding(8).shadow(radius: 3)
                }
            }
            .overlay(alignment: .bottomLeading) {
                HStack {
                    Text(item.format).foregroundStyle(item.pointer ? Color.sea : .white)
                    Spacer(minLength: 2)
                    if let time = item.state.resume?.seconds ?? item.duration, time > 0 {
                        Text(PlaybackGeometry.timestamp(time)).monospacedDigit().foregroundStyle(.white)
                    }
                }
                .font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.8)
                .padding(8).padding(.top, 12)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .bottom) {
                if let resume = item.state.resume {
                    GeometryReader { proxy in
                        Color.sea.frame(width: proxy.size.width * CGFloat(resume.fraction))
                    }.frame(height: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
