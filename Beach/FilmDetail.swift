import SwiftUI

private enum Editor: String, Identifiable {
    case tags = "编辑标签"
    case correction = "纠正刮削"
    var id: String { rawValue }
}

struct FilmDetail: View {
    private enum Destination: Hashable { case history, playlists, frames }

    @Environment(BeachSession.self) private var session
    let initial: Film
    @State private var loaded: Film?
    @State private var editor: Editor?
    @State private var destination: Destination?
    @State private var failure: String?
    @State private var manualChoice: Film?
    @State private var choosingSource = false
    @State private var previewAfterSelection = false
    @AppStorage(FrameTimeline.enabledKey) private var fullTimeline = FrameTimeline.enabledByDefault
    @State private var extras: FilmExtras?
    @State private var expanded = false
    @State private var copied = false
    @State private var showTitle = false
    @AppStorage("beach.play.resume") private var resumePlayback = true
    @AppStorage("beach.play.prepare") private var prepare = true
    @State private var preparedSource: String?
    @State private var checkedSourceID: String?

    private var pinnedSelection: Film? {
        manualChoice ?? (initial.explicitSource == true ? initial : nil)
    }
    private var checkingSource: Bool {
        session.client.emby != nil && pinnedSelection?.sourceKey != checkedSourceID && pinnedSelection != nil
    }

    // A cached card can still list a withdrawn version. Only the refreshed
    // card or a new choice made on the current card can authorize playback.
    private var selectedDetail: Film? {
        let card = session.displayed(loaded ?? initial)
        guard let pinnedSelection else { return card }
        guard !checkingSource else { return nil }
        return card.preservingExplicitSource(from: pinnedSelection)
    }
    private var film: Film {
        selectedDetail ?? session.displayed(loaded ?? initial)
    }
    private var preloadSourceID: String? {
        guard selectedDetail != nil else { return nil }
        return BeachSource.shouldAsk && initial.explicitSource != true ? manualChoice?.sourceKey : film.selectedSource?.id
    }
    private var duration: Double? {
        if film.state.duration > 0 { return film.state.duration }
        if let length = film.duration, length > 0 { return length }
        return extras?.duration
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text(film.title)
                    .font(.title3.weight(.semibold)).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).padding(.horizontal)
                    .onDisappear { showTitle = true }
                    .onAppear { showTitle = false }
                if checkingSource && failure == nil {
                    ProgressView("正在核对片源…").padding(.horizontal)
                } else if selectedDetail == nil {
                    Label("所选片源已不可用。", systemImage: "play.slash")
                        .foregroundStyle(.secondary).padding(.horizontal)
                    if !checkingSource && !film.playbackSources.isEmpty {
                        Button("重新选择片源", systemImage: "rectangle.stack") { choosingSource = true }
                            .padding(.horizontal)
                    }
                } else {
                    primaryAction
                }
                if selectedDetail != nil, let source = film.selectedSource {
                    Button { choosingSource = true } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "rectangle.stack")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.displayName).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                if !source.summary.isEmpty {
                                    Text(source.summary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text("片源 · \(film.playbackSources.count)").font(.subheadline).fixedSize()
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }.frame(minHeight: 44).multilineTextAlignment(.leading)
                    }.padding(.horizontal)
                }
                HStack(spacing: 20) {
                    if fullTimeline, selectedDetail != nil, film.selectedSource != nil, film.playable {
                        Button("全片画面", systemImage: "rectangle.grid.2x2") {
                            if BeachSource.shouldAsk && manualChoice == nil {
                                previewAfterSelection = true
                                choosingSource = true
                            } else {
                                destination = .frames
                            }
                        }
                    }
                    NavigationLink { MomentsGallery(filmID: film.id) } label: {
                        Label("精彩时刻", systemImage: "bookmark")
                    }
                }
                .font(.subheadline.weight(.medium)).padding(.horizontal)
                VStack(alignment: .leading, spacing: 12) {
                    FilmWatchStats(film: film, knownDuration: duration)
                    Divider()
                    metadata
                    rating
                    FilmActions(film: film)
                    if let marks = film.markedSources, !marks.isEmpty, (film.embySources?.count ?? 0) > 1 {
                        Text(marks.joined(separator: "    ")).font(.caption).foregroundStyle(.secondary)
                    }
                    if !film.state.likeReason.isEmpty {
                        Label(film.state.likeReason, systemImage: "quote.opening")
                            .font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .padding(12)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal)
                if let failure { RetryStrip(message: failure) { await load() } }
                if let summary = extras?.summary, !summary.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("简介").font(.headline)
                        Text(summary).font(.subheadline).lineSpacing(4).lineLimit(expanded || summary.count <= 65 ? nil : 3)
                            .foregroundStyle(.secondary).textSelection(.enabled)
                        if summary.count > 65 {
                            Button(expanded ? "收起" : "展开全文") { expanded.toggle() }.font(.footnote)
                        }
                    }.padding(.horizontal)
                }
                categories
                actors
                if let extras, extras.stills > 0 {
                    FilmStills(id: film.id, count: extras.stills)
                }
                DetailRecommendations(film: film).id(film.id)
            }
            .padding(.top, 6).padding(.bottom, 22)
        }
        .beachBackground(plain: true)
        .navigationTitle(showTitle ? film.title : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { BeachAssistant(film: film) } label: {
                    Label("AI 助手与翻译", systemImage: "sparkles")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("观看记录", systemImage: "clock.arrow.circlepath") { destination = .history }
                    Button("相关片单", systemImage: "list.bullet") { destination = .playlists }
                    Divider()
                    Button("编辑标签", systemImage: "tag") { editor = .tags }
                    Button("纠正刮削", systemImage: "pencil") { editor = .correction }
                    if film.state.position > 0 {
                        Button("清除进度", systemImage: "arrow.counterclockwise") {
                            Task { await session.edit(.progress(position: 0, duration: film.state.duration), for: film) }
                        }
                    }
                } label: { Label("管理影片", systemImage: "ellipsis") }
            }
        }
        .navigationDestination(item: $destination) { page in
            switch page {
            case .history: watchHistory
            case .playlists: Playlists(film: film)
            case .frames:
                if fullTimeline, selectedDetail != nil, let source = film.selectedSource {
                    FilmFramePreview(film: film, source: source, duration: source.duration ?? duration ?? 0)
                        .id(source.id)
                }
            }
        }
        .sheet(item: $editor) { action in
            FilmEditor(action: action, film: film)
        }
        .sheet(isPresented: $choosingSource, onDismiss: {
            if fullTimeline && previewAfterSelection && manualChoice != nil { destination = .frames }
            previewAfterSelection = false
        }) {
            SourceChooser(film: film, current: selectedDetail == nil ? nil : film.selectedSource?.id, position: nil,
                          checkingSource: checkingSource, discoverVersions: pinnedSelection == nil,
                          cancel: { choosingSource = false }) { selected in
                guard !checkingSource,
                      let selected = session.displayed(selected)
                        .preservingExplicitSource(from: selected) else { return }
                // A split can move this version to a different detail page.
                // Clearing the one-play choice must not jump back to its sibling.
                var card = selected
                card.explicitSource = nil
                loaded = session.displayed(card)
                checkedSourceID = selected.sourceKey
                failure = nil
                manualChoice = selected
                choosingSource = false
            }
        }
        .onChange(of: fullTimeline) { _, enabled in
            if !enabled && destination == .frames { destination = nil }
        }
        .task(id: preloadSourceID) {
            guard selectedDetail != nil else { return }
            await preload(film)
        }
        .task(id: session.revision) { await load() }
        .task(id: film.id) {
            let id = film.id
            extras = nil
            if let value = try? await session.client.extras(id: id), !Task.isCancelled, film.id == id { extras = value }
        }
        .task { try? await session.loadPlaylists() }
    }

    private func preload(_ item: Film) async {
        let source = item.selectedSource
        let key = source?.id ?? "film:\(item.id)"
        guard prepare, !VideoPreferences.startViaEmby(connected: session.client.emby != nil),
              item.playable, session.playing == nil, preparedSource != key,
              source?.strm ?? item.pointer,
              !BeachSource.shouldAsk || item.explicitSource == true || source == nil,
              await session.videos.allowsLink(source?.libraryID) else { return }
        let client = session.client
        guard !Task.isCancelled, let url = try? await session.links.resolve(item.id, sourceID: source?.id, preload: true, fetch: {
            try await client.preloadLink(for: item)
        }), !Task.isCancelled, session.playing == nil else { return }
        preparedSource = key
        await session.videos.warm(url: url, film: item)
    }

    private var primaryAction: some View {
        Button {
            guard selectedDetail != nil else { return }
            if film.playable {
                preparedSource = film.selectedSource?.id ?? "film:\(film.id)"
                session.playing = film
                if initial.explicitSource != true { manualChoice = nil }
            } else { session.notice = "当前影片没有可播放的片源。" }
        } label: {
            Rectangle().fill(.black).aspectRatio(1.5, contentMode: .fit)
                .overlay {
                    Poster(client: session.client, cache: session.cache, film: film, landscape: true)
                        .id(session.client.emby != nil && session.revision == 0)
                }
                .clipped()
                .overlay {
                    Color.black.opacity(0.14)
                    Image(systemName: film.playable ? "play.fill" : "play.slash")
                        .font(.system(size: 28, weight: .medium))
                        .offset(x: film.playable ? 2 : 0)
                        .frame(width: 70, height: 70)
                        .background(.black.opacity(0.42), in: Circle())
                        .overlay { Circle().stroke(.white.opacity(0.7), lineWidth: 1) }
                }
                .overlay(alignment: .bottomLeading) {
                    if resumePlayback, let resume = film.state.resume {
                        Label("继续播放  " + PlaybackGeometry.timestamp(resume.seconds), systemImage: "play.fill")
                            .font(.footnote.monospacedDigit().weight(.medium)).padding(7)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 6)).padding(12)
                    }
                }
                .foregroundStyle(.white).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(film.playable ? "播放正片" : "暂无片源")
    }

    private var watchHistory: some View {
        List {
            Section(film.code ?? film.title) {
                FilmWatchStats(film: film, knownDuration: duration)
            }
            if !film.state.likeReason.isEmpty {
                Section("喜欢理由") { Text(film.state.likeReason).textSelection(.enabled) }
            }
            NavigationLink("全部观看历史") { WatchHistory() }
        }
        .beachBackground(grouped: true)
        .navigationTitle("观看记录")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var rating: some View {
        let score = film.state.rating
        return Menu {
            ForEach((1...10).reversed(), id: \.self) { value in
                Button("\(value) 分") { Task { await session.edit(.rating(value * 10), for: film) } }
            }
            if score > 0 {
                Button("清除评分", role: .destructive) { Task { await session.edit(.rating(0), for: film) } }
            }
        } label: {
            HStack(spacing: 8) {
                Text("我的评分").font(.subheadline)
                ForEach(1...5, id: \.self) { index in
                    let remaining = score - (index - 1) * 20
                    Image(systemName: remaining >= 20 ? "star.fill" : remaining >= 10 ? "star.leadinghalf.filled" : "star")
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text(score == 0 ? "未评分" : "\((Double(score) / 10).formatted()) 分")
                    .font(.subheadline.monospacedDigit())
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .foregroundStyle(.secondary).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("评分")
        .accessibilityValue(score == 0 ? "未评分" : "\((Double(score) / 10).formatted()) 分")
    }

    private var metadata: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 9) {
            if let code = film.code, !code.isEmpty {
                GridRow {
                    Text("番号").foregroundStyle(.secondary)
                    Button {
                        UIPasteboard.general.string = code
                        copied = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(code).underline()
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.footnote)
                        }
                    }.accessibilityLabel("复制番号 " + code)
                    .task(id: copied) {
                        if copied {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    }
                }
            }
            row("发行日期", film.releaseDate ?? extras?.releaseDate)
            if let duration { row("时长", PlaybackGeometry.timestamp(duration)) }
            row("导演", extras?.director)
            linkRow("片商", film.studio, .studio)
            linkRow("系列", film.series, .series)
            if let raw = film.originalTitle, raw != film.title { row("原名", raw) }
            if let width = film.width, let height = film.height, width > 0, height > 0 {
                row("格式", "\(film.format)  ·  \(width) × \(height)")
            } else { row("格式", film.format) }
            if let score = extras?.rating, score > 0 {
                row("资料评分", String(format: "%.1f / 10", score))
            }
        }.font(.subheadline)
    }

    @ViewBuilder private func row(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary).fixedSize()
                Text(value).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func linkRow(_ label: String, _ name: String?, _ kind: FacetKind) -> some View {
        if let name, !name.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary).fixedSize()
                NavigationLink { BrowseFilms(facet: BeachFollow(kind: kind.rawValue, name: name)) } label: {
                    Text(name).underline().multilineTextAlignment(.leading)
                }
            }
        }
    }

    @ViewBuilder private var categories: some View {
        if !film.tags.isEmpty {
            HStack(spacing: 10) {
                Text("类别").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(film.tags, id: \.self) { tag in
                            NavigationLink { BrowseFilms(facet: BeachFollow(kind: "tag", name: tag)) } label: {
                                Text(tag).font(.subheadline).padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(Color.secondary.opacity(0.14), in: Capsule()).frame(minHeight: 44)
                            }.buttonStyle(.plain)
                        }
                    }.padding(.trailing)
                }
            }.padding(.leading)
        }
    }

    @ViewBuilder private var actors: some View {
        if !film.performers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("演员").font(.headline).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(film.performers, id: \.self) { actor in
                            NavigationLink { BrowseFilms(facet: BeachFollow(kind: "actor", name: actor)) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    EntityIcon(kind: .actor, name: actor, size: 84, square: true)
                                    Text(actor).font(.caption).foregroundStyle(.blue).lineLimit(2)
                                }.frame(width: 84).multilineTextAlignment(.leading)
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
            }
        }
    }

    private func load() async {
        let id = film.id
        let selection = pinnedSelection
        let pinned = selection?.playbackSources.first { $0.id == selection?.sourceKey }
        checkedSourceID = nil
        failure = nil
        if loaded == nil, let cached = await session.cache.detail(id: initial.id) {
            var item = await session.queue.overlay(cached)
            guard !Task.isCancelled, film.id == id else { return }
            item.state = item.state.merging(initial.state)
            loaded = item
        }
        do {
            let detail = try await session.detail(id: id, pinnedSource: pinned)
            guard !Task.isCancelled, pinnedSelection?.sourceKey == selection?.sourceKey,
                  film.id == id || film.id == detail.id else { return }
            if pinned == nil || !detail.playbackSources.isEmpty { await session.cache.remember(detail) }
            let item = await session.queue.overlay(detail)
            guard !Task.isCancelled, pinnedSelection?.sourceKey == selection?.sourceKey,
                  film.id == id || film.id == detail.id else { return }
            loaded = item
            checkedSourceID = selection?.sourceKey
            failure = nil
        } catch {
            guard !Task.isCancelled, film.id == id, pinnedSelection?.sourceKey == selection?.sourceKey else { return }
            failure = readableError(error)
        }
    }
}

private struct DetailRecommendations: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    @State private var cast: [Film] = []
    @State private var related: [Film] = []
    @State private var failure: String?

    var body: some View {
        let playing = related.filter { session.displayed($0).state.resume != nil }
        let taken = Set(playing.map(\.id))
        let same = Array(cast.filter { !taken.contains($0.id) }.prefix(12))
        let used = taken.union(same.map(\.id))
        let remaining = related.filter { !used.contains($0.id) }
        VStack(alignment: .leading, spacing: 18) {
            rail("接着看", playing)
            rail("TA 还出演过", same)
            rail("你可能也喜欢", remaining)
            if let failure { RetryStrip(message: failure, retry: load) }
        }
        .task(id: film.performers.first) { await load() }
    }

    @ViewBuilder private func rail(_ title: String, _ films: [Film]) -> some View {
        if !films.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(films) { source in
                            let item = session.displayed(source)
                            NavigationLink { FilmDetail(initial: item) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Poster(client: session.client, cache: session.cache, film: item)
                                        .frame(width: 110, height: 151)
                                        .overlay(alignment: .bottom) {
                                            if let entry = item.state.resume {
                                                ProgressView(value: entry.fraction).tint(Color.sea)
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(item.code ?? item.title).font(.caption).foregroundStyle(.blue).lineLimit(1)
                                }.frame(width: 110, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.title)
                            .contextMenu {
                                if item.playable {
                                    Button("播放", systemImage: "play.fill") { session.playing = item }
                                }
                                if let reason = item.recommendationReason { Text(reason) }
                            }
                        }
                    }.scrollTargetLayout().padding(.horizontal)
                }.scrollTargetBehavior(.viewAligned)
            }
        }
    }

    private func load() async {
        do {
            let values = try await session.client.related(id: film.id)
            guard !Task.isCancelled else { return }
            related = await session.queue.overlay(values.filter { $0.id != film.id })
            failure = nil
        } catch { if !Task.isCancelled { failure = readableError(error) } }
        if let actor = film.performers.first {
            let page: LibraryPage? = try? await session.client.discover("-films", params: [
                "actor": actor, "limit": "32", "sort": "release"
            ])
            guard !Task.isCancelled else { return }
            let matches = (page?.items ?? related.filter { $0.performers.contains(actor) })
                .filter { $0.id != film.id && $0.artworkID != nil }
            cast = page == nil ? matches : await session.queue.overlay(matches)
        }
    }
}

private struct FilmEditor: View {
    let action: Editor
    let film: Film
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var code = ""
    @State private var tags = ""
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                switch action {
                case .tags:
                    Section("每行一个标签") { TextEditor(text: $tags).frame(minHeight: 180) }
                case .correction:
                    Section {
                        TextField("编号", text: $code)
                        TextField("片名", text: $title, axis: .vertical)
                    } footer: { Text("只修正此片的资料，不改动源文件。") }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(saving)
            .beachBackground(grouped: true)
            .navigationTitle(action.rawValue).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await submit() } }.disabled(saving)
                }
            }
            .onAppear {
                tags = film.tags.joined(separator: "\n")
                title = film.catalogTitle ?? ""
                code = film.code ?? ""
            }
        }.interactiveDismissDisabled(saving)
    }

    private func submit() async {
        saving = true
        defer { saving = false }
        do {
            let client = session.client
            let trim = CharacterSet.whitespacesAndNewlines
            switch action {
            case .tags:
                var seen = Set<String>()
                let names = tags.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: trim) }
                    .filter { !$0.isEmpty && seen.insert($0).inserted }
                let result = try await client.tags(id: film.id, tags: names)
                await session.corrected(result)
            case .correction:
                let codeValue = code.trimmingCharacters(in: trim)
                let titleValue = title.trimmingCharacters(in: trim)
                guard !codeValue.isEmpty || !titleValue.isEmpty else { throw BeachError("请填写编号或片名。") }
                let result = try await client.correct(id: film.id, code: codeValue.isEmpty ? nil : codeValue,
                    title: titleValue.isEmpty ? nil : titleValue)
                await session.corrected(result)
            }
            dismiss()
        } catch { failure = readableError(error) }
    }
}
