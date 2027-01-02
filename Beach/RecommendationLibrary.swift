import SwiftUI

struct RecommendationLibrary: View {
    @Environment(BeachSession.self) private var session
    let hidden: Bool
    @State private var pages: RecommendationPages
    @State private var visible = Set<Int>()
    @State private var loading: UUID?
    @State private var failure: String?

    init(hidden: Bool, initialOrder: RecommendationOrder = .init(), sort: HomeLayout.Sort = .original) {
        self.hidden = hidden
        _pages = State(initialValue: RecommendationPages(order: initialOrder, sort: sort))
    }

    private var films: [Film] { pages.films }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                FilmGrid(films: films, recommendation: true, hidden: hidden) { id, shown in
                    if shown { visible.insert(id) } else { visible.remove(id) }
                }
                if let failure {
                    RetryStrip(message: failure) { await fetch(reset: films.isEmpty) }
                } else if pages.more {
                    ProgressView().task(id: pages.offset) { await fetch(reset: false) }
                } else if films.isEmpty {
                    if loading != nil { LoadingGrid() }
                    else {
                        ContentUnavailableView(hidden ? "暂无不感兴趣的影片" : "暂无推荐",
                                               systemImage: hidden ? "hand.thumbsdown" : "film")
                    }
                }
            }.padding(.vertical)
        }
        .id(pages.generation)
        .beachBackground()
        .navigationTitle(hidden ? "不感兴趣" : "为你推荐")
        .toolbar {
            if !hidden {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("换一批", systemImage: "shuffle") {
                        let first = films.firstIndex { visible.contains($0.id) } ?? 0
                        let start = min(first, max(0, films.count - 20))
                        let previous = Set(films.dropFirst(start).prefix(20).map(\.id))
                        let next = pages.order.shuffled(excluding: previous)
                        visible.removeAll()
                        pages.restart(order: next)
                    }.disabled(loading != nil)
                }
            }
        }
        .task(id: pages.generation) { await fetch(reset: true) }
        .onChange(of: session.recommendationChange) { _, change in
            guard change != nil else { return }
            visible.removeAll()
            pages.restart()
        }
        .refreshable { await fetch(reset: true) }
    }

    private func fetch(reset: Bool) async {
        guard reset || loading == nil else { return }
        let id = UUID()
        let generation = pages.generation
        let order = pages.order
        loading = id
        failure = nil
        defer { if loading == id { loading = nil } }
        let start = reset ? 0 : pages.offset
        do {
            let keeping = session.home?.recommendationOrder == order ? session.home?.recommended.map(\.id) ?? [] : []
            let page = try await session.client.recommendations(hidden: hidden, seed: order.seed, offset: start,
                                                                 exclude: order.exclude, preserving: keeping)
            let rows = await session.queue.overlay(page.items)
            guard generation == pages.generation, loading == id, !Task.isCancelled else { return }
            pages.receive(LibraryPage(items: rows, hasMore: page.hasMore), reset: reset)
        } catch {
            if generation == pages.generation && !Task.isCancelled && loading == id { failure = readableError(error) }
        }
    }
}
