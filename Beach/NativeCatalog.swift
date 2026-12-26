import SwiftUI

struct NativeCatalog: View {
    @Environment(BeachSession.self) private var session
    @State private var changing = false
    @State private var seed = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if let message = session.homeError {
                    RetryStrip(message: message) { await session.refresh() }
                }
                if let home = session.home {
                    if session.indexingEmby {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在更新 Emby 媒体库").font(.caption).foregroundStyle(.secondary)
                        }.padding(.horizontal)
                    }
                    DiscoverWalls()
                    if !home.continuing.isEmpty {
                        FilmShelf(title: "继续观看", films: home.continuing, wide: true)
                    }
                    if !home.recent.isEmpty {
                        FilmShelf(title: "最近入库", films: home.recent, wide: false)
                    }
                    if !home.recommended.isEmpty {
                        HStack {
                            NavigationLink {
                                RecommendationLibrary(hidden: false, initialSeed: seed)
                            } label: {
                                HStack(spacing: 6) {
                                    Text("为你推荐").font(.title3.bold())
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                            Spacer()
                            if changing { ProgressView() }
                            Button("换一批", systemImage: "shuffle") {
                                Task { await shuffle() }
                            }.font(.subheadline).disabled(changing)
                        }.padding(.horizontal).padding(.bottom, -10)
                        FilmGrid(films: home.recommended, recommendation: true)
                    }
                    if home.recent.isEmpty && home.continuing.isEmpty && home.recommended.isEmpty {
                        ContentUnavailableView("资料库还没有影片", systemImage: "film")
                    }
                } else if session.homeError == nil {
                    LoadingGrid()
                } else {
                    Button("服务器设置") { session.editingServer = true }
                        .frame(maxWidth: .infinity)
                }
            }.padding(.vertical)
        }
        .beachBackground()
        .navigationTitle("Beach")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { BeachAssistant() } label: {
                    Label("AI 助手", systemImage: "sparkles")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { WatchHistory() } label: {
                    Label("观看历史", systemImage: "clock.arrow.circlepath")
                }
            }
            ToolbarItem(placement: .topBarTrailing) { SearchLink() }
        }
        .onChange(of: session.revision) { _, _ in seed = 0 }
        .refreshable { await session.refresh() }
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

private struct FilmShelf: View {
    let title: String
    let films: [Film]
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink {
                if wide { WatchHistory(scope: "unfinished") }
                else { BrowseFilms() }
            } label: {
                HStack(spacing: 7) {
                    Text(title).font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(films) { film in
                        FilmCard(film: film, wide: wide).frame(width: wide ? 232 : 126)
                    }
                }.scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, 16, for: .scrollContent)
        }
    }
}

private let posterColumns = [GridItem(.adaptive(minimum: 98, maximum: 160), spacing: 12)]

struct FilmGrid: View {
    let films: [Film]
    var recommendation = false
    var hidden = false
    var showReleaseDate = false

    var body: some View {
        LazyVGrid(columns: posterColumns, alignment: .leading, spacing: 18) {
            ForEach(films) { film in
                FilmCard(film: film, recommendation: recommendation, hidden: hidden, showReleaseDate: showReleaseDate)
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
