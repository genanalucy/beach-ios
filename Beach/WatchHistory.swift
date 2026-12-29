import SwiftUI

struct WatchHistory: View {
    @Environment(BeachSession.self) private var session
    @State private var scope: String
    @State private var search = ""
    @State private var items: [HistoryItem] = []
    @State private var loadedFilter: String?
    @State private var offset = 0
    @State private var more = false
    @State private var request: UUID?
    @State private var failure: String?
    @State private var removing: HistoryItem?

    init(scope: String = "all") { _scope = State(initialValue: scope) }

    private var filter: String { "\(session.id)|\(scope)|\(search)" }
    private var query: String { "\(session.visibleHistoryRevision ?? "covered")|\(filter)" }

    private var groups: [(day: Date, films: [HistoryItem])] {
        guard !session.erased, loadedFilter == filter else { return [] }
        // Keep unaffected rows while refreshing. A sync receipt alone cannot
        // reconstruct membership, date or completion for a newer history edit.
        let visible = session.client.emby != nil ? items : items.filter { row in
            session.displayed(row.film).state.versions.progress <= row.film.state.versions.progress
        }
        let byDate = Dictionary(grouping: visible) { row in
            row.lastPlayed.map { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0)) } ?? .distantPast
        }
        return byDate.keys.sorted(by: >).map { ($0, byDate[$0] ?? []) }
    }

    var body: some View {
        List {
            Picker("播放状态", selection: $scope) {
                Text("全部").tag("all")
                Text("未看完").tag("unfinished")
                Text("已看完").tag("completed")
            }
            .pickerStyle(.segmented).listRowSeparator(.hidden)
            ForEach(groups, id: \.day) { group in
                Section {
                    ForEach(group.films) { row in
                        historyRow(row)
                    }
                } header: {
                    Text(dayTitle(group.day)).font(.headline).foregroundStyle(.primary)
                }
            }
            if let failure {
                RetryStrip(message: failure) { await load(reset: !more) }
            } else if more {
                ProgressView().frame(maxWidth: .infinity)
                    .task(id: offset) { await load(reset: false) }
            } else if items.isEmpty {
                if request != nil { ProgressView().frame(maxWidth: .infinity) }
                else { ContentUnavailableView("没有匹配的观看记录", systemImage: "clock.arrow.circlepath") }
            }
        }
        .listStyle(.plain)
        .beachBackground()
        .navigationTitle("观看历史")
        .searchable(text: $search, prompt: "片名、编号或演员")
        .task(id: query) {
            if loadedFilter != filter { removing = nil }
            if !search.isEmpty {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            await load(reset: true)
        }
        .refreshable { await load(reset: true) }
        .confirmationDialog("删除这部影片的观看记录和续播进度？",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { row in
            Button("删除观看记录", role: .destructive) { change(row, complete: false) }
        } message: { row in Text(row.film.title) }
    }

    private func dayTitle(_ date: Date) -> String {
        if date == .distantPast { return "更早" }
        if Calendar.current.isDateInToday(date) { return "今天" }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func historyRow(_ row: HistoryItem) -> some View {
        let film = session.displayed(row.film)
        return HStack(spacing: 12) {
            Button { session.playing = film } label: {
                Poster(client: session.client, cache: session.cache, film: film)
                    .frame(width: 108, height: 68)
                    .overlay {
                        Image(systemName: "play.fill").font(.caption).foregroundStyle(.white)
                            .frame(width: 30, height: 30).background(.black.opacity(0.52), in: Circle())
                    }
                    .overlay(alignment: .bottom) {
                        if let resume = film.state.resume {
                            ProgressView(value: resume.fraction).tint(Color.sea)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain).disabled(!film.playable).accessibilityLabel("播放 \(film.title)")
            NavigationLink { FilmDetail(initial: film) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(film.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    HStack(spacing: 6) {
                        if let timestamp = row.lastPlayed {
                            Text(Date(timeIntervalSince1970: timestamp), style: .time)
                        }
                        if row.completed {
                            Text("已看完").foregroundStyle(Color.beachAccent)
                        } else if film.state.position > 0 {
                            Text("看到 " + PlaybackGeometry.timestamp(film.state.position))
                        }
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
                    if row.playCount > 1 {
                        Text("播放 \(row.playCount) 次").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除记录", systemImage: "trash", role: .destructive) { removing = row }
            if !row.completed {
                Button("已看完", systemImage: "checkmark.circle") { change(row, complete: true) }.tint(Color.sea)
            }
        }
        .contextMenu {
            Button(film.state.later ? "移出稍后看" : "稍后看", systemImage: "clock") {
                Task { await session.edit(.later(!film.state.later), for: film) }
            }
            if !row.completed {
                Button("标为已看完", systemImage: "checkmark.circle") { change(row, complete: true) }
            }
            Button("删除观看记录", systemImage: "trash", role: .destructive) { removing = row }
        }
    }

    private func change(_ row: HistoryItem, complete: Bool) {
        let owner = session
        let original = query
        Task {
            guard !owner.erased, original == query, loadedFilter == filter,
                  owner.displayed(row.film).state.versions.progress == row.film.state.versions.progress else { return }
            await owner.edit(.history(complete: complete), for: row.film)
            // A sync (including a conflict) starts an authoritative refresh.
            // Apply the optimistic change only while the edit is still offline.
            guard !owner.erased, original == query, owner.notice == nil,
                  let i = items.firstIndex(where: { $0.id == row.id }) else { return }
            if complete && scope != "unfinished" {
                items[i].completed = true
            } else {
                items.remove(at: i)
                offset = max(0, offset - 1)
            }
        }
    }

    private func load(reset: Bool) async {
        guard !session.erased, session.visibleHistoryRevision != nil, !Task.isCancelled,
              reset || (request == nil && more && loadedFilter == filter) else { return }
        let owner = session
        let original = query
        let token = UUID()
        request = token
        failure = nil
        if reset { more = false }
        defer { if request == token { request = nil } }
        let start = reset ? 0 : offset
        let requestedFilter = filter
        // A progress save can refresh an open list while the user is browsing later pages.
        let keepCount = reset && loadedFilter == requestedFilter ? offset : 0
        do {
            let page = try await owner.client.history(search: search, scope: scope, offset: start,
                                                      minimumCount: keepCount)
            guard !owner.erased, request == token, original == query, !Task.isCancelled else { return }
            let rows = await owner.queue.overlayHistory(page.items, scope: scope)
            guard !owner.erased, request == token, original == query, !Task.isCancelled else { return }
            // A stale prefix can skip a title that has since moved to the top.
            // Keep the last good window and retry it from the beginning.
            if owner.client.emby == nil, page.items.contains(where: { row in
                owner.displayed(row.film).state.versions.progress > row.film.state.versions.progress
            }) {
                more = false
                failure = "观看记录已更新，请重试。"
                return
            }
            var visited = Set(reset ? [] : items.map(\.id))
            items = (reset ? [] : items) + rows.filter { visited.insert($0.id).inserted }
            loadedFilter = requestedFilter
            offset = start + page.items.count
            more = page.hasMore && !page.items.isEmpty
        } catch {
            if !owner.erased, request == token, original == query, !Task.isCancelled { failure = readableError(error) }
        }
    }
}
