import SwiftUI

struct RecommendationLibrary: View {
    @Environment(BeachSession.self) private var session
    let hidden: Bool
    @State private var seed: Int
    @State private var films: [Film] = []
    @State private var offset = 0
    @State private var more = false
    @State private var loading: UUID?
    @State private var failure: String?

    init(hidden: Bool, initialSeed: Int = 0) {
        self.hidden = hidden
        _seed = State(initialValue: initialSeed)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                FilmGrid(films: films, recommendation: true, hidden: hidden)
                if let failure {
                    RetryStrip(message: failure) { await fetch(reset: films.isEmpty) }
                } else if more {
                    ProgressView().task(id: offset) { await fetch(reset: false) }
                } else if films.isEmpty {
                    if loading != nil { LoadingGrid() }
                    else {
                        ContentUnavailableView(hidden ? "暂无不感兴趣的影片" : "暂无推荐",
                                               systemImage: hidden ? "hand.thumbsdown" : "film")
                    }
                }
            }.padding(.vertical)
        }
        .beachBackground()
        .navigationTitle(hidden ? "不感兴趣" : "为你推荐")
        .toolbar {
            if !hidden {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("换一批", systemImage: "shuffle") {
                        seed = Int.random(in: 1...1_000_000)
                    }.disabled(loading != nil)
                }
            }
        }
        .task(id: seed) { await fetch(reset: true) }
        .onChange(of: session.recommendationChange) { _, change in
            guard let change, change.hidden != hidden else { return }
            if films.contains(where: { $0.id == change.id }) {
                films.removeAll { $0.id == change.id }
                offset = max(0, offset - 1)
            }
        }
        .refreshable { await fetch(reset: true) }
    }

    private func fetch(reset: Bool) async {
        guard reset || loading == nil else { return }
        let id = UUID()
        loading = id
        failure = nil
        defer { if loading == id { loading = nil } }
        let start = reset ? 0 : offset
        do {
            let page = try await session.client.recommendations(hidden: hidden, seed: seed, offset: start)
            let rows = await session.queue.overlay(page.items)
            guard loading == id, !Task.isCancelled else { return }
            var seen = Set(reset ? [] : films.map(\.id))
            films = (reset ? [] : films) + rows.filter { seen.insert($0.id).inserted }
            offset = start + page.items.count
            more = page.hasMore && !page.items.isEmpty
        } catch { if !Task.isCancelled && loading == id { failure = readableError(error) } }
    }
}
