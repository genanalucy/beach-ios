import SwiftUI

struct PlaylistDetail: View {
    @Environment(BeachSession.self) private var session
    let listID: Int
    @State private var films: [Int: Film] = [:]
    @State private var query = ""
    @State private var adding = false
    @State private var editing: EditMode = .inactive
    @State private var selection = Set<Int>()
    @State private var removing = Set<Int>()
    @State private var saving = false
    @State private var loading = false
    @State private var failure: String?
    @State private var saveError: String?
    @State private var request: UUID?
    @AppStorage("beach.library.playlist.grid") private var grid = false

    private var list: BeachPlaylist? {
        let id = session.resolvePlaylistID(listID)
        return session.playlists.first { $0.id == id }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if let list {
                content(list)
                    .beachBackground()
                    .navigationTitle(list.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { tools(list) }
                    .task(id: list.id) { await load() }
                    .refreshable { await refresh() }
                    .sheet(isPresented: $adding) {
                        PlaylistPicker(existing: Set(list.assetIDs)) { additions in
                            guard var latest = self.list else { throw BeachError("片单已不存在。") }
                            let existing = Set(latest.assetIDs)
                            latest.assetIDs += additions.map(\.id).filter { !existing.contains($0) }
                            try await session.save(latest)
                            for film in additions { films[film.id] = film }
                            query = ""
                        }
                    }
            } else {
                ContentUnavailableView("片单已不存在", systemImage: "rectangle.stack.badge.minus")
            }
        }
        .confirmationDialog("从片单移除 \(removing.count) 部影片？", isPresented: Binding(
            get: { !removing.isEmpty }, set: { if !$0 { removing = [] } }
        ), titleVisibility: .visible, presenting: removing) { ids in
            Button("从片单移除", role: .destructive) {
                guard var latest = list else { return }
                latest.assetIDs.removeAll { ids.contains($0) }
                save(latest)
            }
        } message: { _ in Text("资料库中的影片会保留。") }
    }

    @ToolbarContentBuilder private func tools(_ list: BeachPlaylist) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if editing.isEditing {
                Button("完成") { finishEditing() }.disabled(saving)
            } else {
                Button("添加影片", systemImage: "plus") { adding = true }
                    .disabled(saving || list.assetIDs.count >= 200)
                Menu {
                    Button("编辑与排序", systemImage: "arrow.up.arrow.down") {
                        query = ""
                        withAnimation { editing = .active }
                    }.disabled(list.assetIDs.isEmpty || saving)
                    Button(grid ? "列表显示" : "海报显示", systemImage: grid ? "list.bullet" : "square.grid.2x2") {
                        grid.toggle()
                    }
                    if list.id > 0 {
                        NavigationLink { BrowseFilms(playlist: list) } label: {
                            Label("筛选与排序", systemImage: "line.3.horizontal.decrease.circle")
                        }
                    }
                } label: { Label("管理片单", systemImage: "ellipsis.circle") }
            }
        }
    }

    @ViewBuilder private func content(_ list: BeachPlaylist) -> some View {
        let ids = list.assetIDs.filter { id in
            term.isEmpty || String(id) == term || films[id]?.matchesPlaylistSearch(term) == true
        }
        VStack(spacing: 0) {
            if let failure { RetryStrip(message: failure, retry: refresh).padding(.vertical, 8) }
            if let saveError { Text(saveError).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
            if editing.isEditing {
                editor(list)
            } else {
                results(list, ids: ids)
                    .searchable(text: $query, prompt: "搜索片单中的影片")
            }
        }
    }

    @ViewBuilder private func results(_ list: BeachPlaylist, ids: [Int]) -> some View {
        if list.assetIDs.isEmpty {
            ContentUnavailableView {
                Label("片单还是空的", systemImage: "rectangle.stack")
            } actions: {
                Button("添加影片", systemImage: "plus") { adding = true }
            }
        } else if ids.isEmpty {
            if loading { ProgressView() }
            else { ContentUnavailableView.search(text: term) }
        } else if grid {
            ScrollView {
                FilmGrid(films: ids.compactMap { films[$0] }).padding(.vertical)
                let missing = ids.filter { films[$0] == nil }
                if !missing.isEmpty {
                    if loading { ProgressView() }
                    else {
                        Button("\(missing.count) 部影片暂无资料，查看列表") { grid = false }
                            .font(.subheadline)
                    }
                }
            }
        } else {
            List {
                Section("\(ids.count) 部影片") {
                    ForEach(ids, id: \.self) { id in
                        member(id)
                            .swipeActions(allowsFullSwipe: false) {
                                Button("移除", systemImage: "minus.circle", role: .destructive) { removing = [id] }
                            }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private func member(_ id: Int) -> some View {
        if let item = films[id] {
            let film = session.displayed(item)
            NavigationLink { FilmDetail(initial: film) } label: { PlaylistFilmRow(film: film) }
                .swipeActions(edge: .leading) {
                    if film.playable {
                        Button("播放", systemImage: "play.fill") { session.playing = film }.tint(Color.sea)
                    }
                }
                .contextMenu {
                    if film.playable {
                        Button("播放", systemImage: "play.fill") { session.playing = film }
                    }
                    Button("从片单移除", systemImage: "minus.circle", role: .destructive) { removing = [id] }
                }
        } else {
            unavailable(id)
        }
    }

    private func unavailable(_ id: Int) -> some View {
        HStack {
            if loading { ProgressView() }
            else { Image(systemName: "film") }
            Text("影片 #\(id)")
            Spacer()
            if !loading { Text("暂无资料").font(.caption) }
        }.foregroundStyle(.secondary).frame(minHeight: 48)
    }

    private func editor(_ list: BeachPlaylist) -> some View {
        List(selection: $selection) {
            ForEach(list.assetIDs, id: \.self) { id in
                Group {
                    if let film = films[id] { PlaylistFilmRow(film: session.displayed(film)) }
                    else { unavailable(id) }
                }.tag(id)
            }
            .onMove { source, destination in
                guard !saving, self.list == list else { return }
                var changed = list
                changed.assetIDs.move(fromOffsets: source, toOffset: destination)
                save(changed)
            }
        }
        .listStyle(.plain)
        .environment(\.editMode, $editing)
        .safeAreaInset(edge: .bottom) {
            HStack {
                let all = Set(list.assetIDs)
                Button(selection == all ? "取消全选" : "全选") { selection = selection == all ? [] : all }
                Spacer()
                Button("移除所选 (\(selection.count))", role: .destructive) { removing = selection }
                    .disabled(selection.isEmpty)
            }
            .padding().background(.bar)
        }
        .disabled(saving)
        .onChange(of: list.assetIDs) { _, ids in selection.formIntersection(ids) }
    }

    private func finishEditing() {
        selection = []
        withAnimation { editing = .inactive }
    }

    private func save(_ change: BeachPlaylist) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await session.save(change)
                if change.assetIDs.isEmpty { finishEditing() }
                saveError = nil
            } catch { saveError = readableError(error) }
        }
    }

    private func refresh() async {
        await session.synchronize()
        do { try await session.loadPlaylists() }
        catch { if !Task.isCancelled { failure = readableError(error) }; return }
        await load()
    }

    private func load() async {
        guard let list else { return }
        let token = UUID()
        request = token
        loading = true
        failure = nil
        defer { if request == token { loading = false } }
        let local = await session.cache.recent()
        let home = session.home ?? BeachHome()
        let cached = await session.queue.overlay(local + home.continuing + home.recent + home.recommended)
        guard token == request, !Task.isCancelled else { return }
        let members = Set(list.assetIDs)
        for item in cached where members.contains(item.id) && films[item.id] == nil { films[item.id] = item }
        guard list.id > 0, !members.isEmpty else { return }
        do {
            let page = try await session.client.browse(playlistID: list.id, limit: 200)
            let rows = await session.queue.overlay(page.items)
            guard token == request, !Task.isCancelled else { return }
            for item in rows { films[item.id] = item }
        } catch {
            if token == request, !Task.isCancelled { failure = readableError(error) }
        }
    }
}

private struct PlaylistFilmRow: View {
    @Environment(BeachSession.self) private var session
    let film: Film

    var body: some View {
        HStack(spacing: 12) {
            Poster(client: session.client, cache: session.cache, film: film)
                .frame(width: 48, height: 68).clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .bottomLeading) {
                    if let resume = film.state.resume {
                        Color.sea.frame(width: 48 * CGFloat(resume.fraction), height: 3)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(film.title).font(.subheadline.weight(.medium)).lineLimit(2)
                HStack(spacing: 8) {
                    if let code = film.code, !code.isEmpty { Text(code) }
                    if let time = film.duration, time > 0 {
                        Text(PlaybackGeometry.timestamp(time)).monospacedDigit()
                    } else { Text(film.format) }
                    if film.state.favorite { Image(systemName: "heart.fill").foregroundStyle(.pink) }
                }.font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }.contentShape(Rectangle())
    }
}

private extension Film {
    func matchesPlaylistSearch(_ term: String) -> Bool {
        let fields = [title, name, originalTitle ?? "", code ?? "", studio ?? "", series ?? ""]
        return (fields + tags + performers).contains { $0.localizedStandardContains(term) }
    }
}

private struct PlaylistPicker: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let existing: Set<Int>
    let add: ([Film]) async throws -> Void
    @State private var query = ""
    @State private var selected: [Film] = []
    @State private var rows: [Film] = []
    @State private var offset = 0
    @State private var more = false
    @State private var request: UUID?
    @State private var errorMessage: String?
    @State private var saving = false
    @State private var failure: String?
    @State private var showSelection = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var full: Bool { selected.count + existing.count >= 200 }

    var body: some View {
        NavigationStack {
            List {
                if !selected.isEmpty {
                    Button(showSelection ? "查看资料库" : "查看已选 \(selected.count) 部",
                           systemImage: showSelection ? "film" : "checkmark.circle.fill") {
                        showSelection.toggle()
                    }
                }
                if full { Text("片单已满，每个片单最多 200 部。").font(.footnote).foregroundStyle(.secondary) }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                if !showSelection, let failure {
                    RetryStrip(message: failure) { await search(reset: offset == 0) }
                }
                ForEach(showSelection ? selected : rows) { item in option(item) }
                if !showSelection {
                    if request != nil { ProgressView().frame(maxWidth: .infinity) }
                    else if more && failure == nil {
                        Button("加载更多") { Task { await search(reset: false) } }
                            .frame(maxWidth: .infinity)
                    } else if rows.isEmpty && failure == nil {
                        ContentUnavailableView("没有匹配的影片", systemImage: "film")
                    }
                }
            }
            .listStyle(.plain)
            .beachBackground()
            .navigationTitle("添加影片").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "片名、编号或演员")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加 (\(selected.count))") { submit() }
                        .disabled(selected.isEmpty || selected.count + existing.count > 200)
                }
            }
            .disabled(saving)
            .task(id: term) { await search(reset: true) }
        }.interactiveDismissDisabled(saving)
    }

    private func option(_ item: Film) -> some View {
        let included = existing.contains(item.id)
        let index = selected.firstIndex { $0.id == item.id }
        return Button {
            if let index = selected.firstIndex(where: { $0.id == item.id }) {
                selected.remove(at: index)
                if selected.isEmpty { showSelection = false }
            } else if !full { selected.append(item) }
        } label: {
            HStack {
                PlaylistFilmRow(film: session.displayed(item))
                if included {
                    Text("已加入").font(.caption).foregroundStyle(.secondary)
                } else {
                    Image(systemName: index == nil ? "circle" : "checkmark.circle.fill")
                        .font(.title3).foregroundStyle(index == nil ? Color.secondary : Color.beachAccent)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(included || (index == nil && full))
        .accessibilityValue(included ? "已加入" : (index == nil ? "未选择" : "已选择"))
    }

    private func search(reset: Bool) async {
        guard reset || request == nil else { return }
        let token = UUID()
        let text = term
        request = token
        failure = nil
        defer { if request == token { request = nil } }
        if reset {
            showSelection = false
            rows = []
            more = false
            offset = 0
            if !text.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            let home = session.home ?? BeachHome()
            let recent = await session.cache.recent()
            let local = await session.queue.overlay(recent + home.continuing + home.recent + home.recommended)
            guard token == request, !Task.isCancelled else { return }
            var ids = Set<Int>()
            rows = local.filter { ids.insert($0.id).inserted && (text.isEmpty || $0.matchesPlaylistSearch(text)) }
        }
        do {
            let page = try await session.client.browse(search: text, offset: offset)
            let fresh = await session.queue.overlay(page.items)
            guard token == request, term == text, !Task.isCancelled else { return }
            if reset { rows = [] }
            var ids = Set(rows.map(\.id))
            rows += fresh.filter { ids.insert($0.id).inserted }
            more = page.hasMore && !fresh.isEmpty
            offset += fresh.count
        } catch {
            guard token == request, term == text, !Task.isCancelled else { return }
            failure = readableError(error)
        }
    }

    private func submit() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await add(selected); dismiss() }
            catch { errorMessage = readableError(error) }
        }
    }
}
