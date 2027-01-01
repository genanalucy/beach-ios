import Network
import SwiftUI

struct Library: View {
    private enum LibraryTab: Hashable { case home, library, links, personal }

    @Bindable var session: BeachSession
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(\.scenePhase) private var phase
    @State private var started = false
    @State private var selectedTab: LibraryTab = .home
    @State private var linksPath: [InboxRoute] = []
    @State private var readyPlayerID: UUID?

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack { NativeCatalog() }
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(LibraryTab.home)
            NavigationStack { BrowseFilms() }
                .tabItem { Label("资料库", systemImage: "rectangle.stack.fill") }
                .tag(LibraryTab.library)
            NavigationStack(path: $linksPath) { InboxView(path: $linksPath) }
                .tabItem { Label("链接", systemImage: "link") }
                .tag(LibraryTab.links)
            NavigationStack { PersonalLibrary() }
                .tabItem { Label("我的", systemImage: "person.crop.circle.fill") }
                .badge(session.pending)
                .tag(LibraryTab.personal)
        }
        .onChange(of: inbox.showingInbox, initial: true) { _, showing in
            if showing { openLinks() }
        }
        .onChange(of: inbox.pendingImportText, initial: true) { _, text in
            if text != nil { openLinks() }
        }
        .onChange(of: inbox.pendingPlayTaskID, initial: true) { _, id in
            if id != nil { openLinks() }
        }
        .accessibilityHidden((session.playing != nil || inbox.playing != nil) && session.playerMode == .fullScreen)
        .overlay {
            if let film = session.playing {
                if readyPlayerID == session.playerID {
                    NowPlaying(session: session, film: film)
                        .id(session.playerID)
                } else if session.waitingForPlayerTeardown {
                    let pendingID = session.playerID
                    VStack(spacing: 16) {
                        ProgressView("正在关闭上一个播放器…")
                        Button("取消", role: .cancel) {
                            guard session.playerID == pendingID, readyPlayerID != pendingID else { return }
                            session.playing = nil
                        }
                    }
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            } else if let request = inbox.playing {
                InboxPlayerView(item: request.item, stream: request.stream, onClose: {
                    if inbox.playing?.id == request.id { inbox.closePlayback() }
                })
                .id(inbox.playerID)
            }
        }
        .task(id: session.playing == nil ? nil : session.playerID) {
            guard session.playing != nil, readyPlayerID != session.playerID, !Task.isCancelled else { return }
            let id = session.playerID
            inbox.closePlayback()
            // Wait before mounting NowPlaying, which registers a token of its own.
            guard await session.prepareLibraryPlayer(id), !Task.isCancelled,
                  session.playerID == id, session.playing != nil, !session.erased else { return }
            readyPlayerID = id
        }
        .sheet(isPresented: $session.editingServer) {
            if let store = session.client.emby {
                NavigationStack { EmbySettings(store: store) }
            }
        }
        .onChange(of: session.playing == nil) { _, closed in
            guard closed else { return }
            Task {
                guard session.playing == nil else { return }
                await session.videos.cancel(includePreviews: false)
                await session.links.clear()
                await session.refresh()
            }
        }
        .alert("操作未完成", isPresented: Binding(
            get: { session.notice != nil }, set: { if !$0 { session.notice = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(session.notice ?? "") }
        .task {
            guard !started else { return }
            await session.start()
            started = true
        }
        .onChange(of: phase) { previous, value in
            if previous == .background { session.wallSeed = WallPage.randomSeed() }
            if value == .active && started { Task { await session.refresh() } }
        }
        .task {
            // Also retry on Wi-Fi/VPN changes while the app stays in front.
            let paths = AsyncStream<Bool> { changes in
                let monitor = NWPathMonitor()
                monitor.pathUpdateHandler = { changes.yield($0.status == .satisfied) }
                changes.onTermination = { _ in monitor.cancel() }
                monitor.start(queue: DispatchQueue(label: "beach.network"))
            }
            var first = true
            for await connected in paths {
                if !first && connected && started { await session.refresh() }
                first = false
            }
        }
    }

    private func openLinks() {
        linksPath.removeAll()
        selectedTab = .links
        inbox.showingInbox = false
    }
}

private struct NowPlaying: View {
    let session: BeachSession
    @State private var film: Film
    @State private var checkedSources = false
    @StateObject private var orientation = PlayerOrientation()
    @AppStorage("beach.play.resume") private var resume = true
    @AppStorage("beach.ui.entry") private var entry = "landscape"
    @State private var relay: Bool
    @State private var mode = VideoPreferences.playbackMode()
    @State private var selected: EmbyStream?
    @State private var failedRoute: EmbyRoute?
    @State private var continuation: Double?
    @State private var activeReport: EmbyPlaybackReport?
    @State private var allowSegments = true
    @State private var attempt = UUID()
    @State private var playbackID = UUID()
    @State private var openingProgressVersion: Int
    @State private var openingPendingPlayback: UUID?
    @State private var url: URL?
    @State private var error: String?
    @State private var chosen: BeachSource?
    @State private var choose = false
    @State private var activeSource: BeachSource?
    @State private var checkIn: Task<Void, Never>?
    @State private var playerToken = UUID()

    init(session: BeachSession, film: Film) {
        self.session = session
        _relay = State(initialValue: VideoPreferences.startViaEmby(connected: session.client.emby != nil))
        _film = State(initialValue: film)
        let opening = session.displayed(film).state
        _openingProgressVersion = State(initialValue: opening.versions.progress)
        _openingPendingPlayback = State(initialValue: opening.pendingPlayback)
        _continuation = State(initialValue: session.startingMark?.position)
        _chosen = State(initialValue: film.selectedSource)
        _choose = State(initialValue: film.playbackSources.count > 1 && BeachSource.shouldAsk && film.explicitSource != true)
    }

    private var direct: Bool { !relay && (chosen != nil || film.pointer) }
    private var canFallback: Bool {
        guard let selected, let chosen else { return false }
        return !EmbyPlaybackPlan(mode: mode, strm: chosen.strm, after: selected.route).routes.isEmpty
    }
    private var routeAction: String? {
        if chosen != nil { return relay ? "本次使用直连" : "本次通过 Emby 播放" }
        return direct ? "本次经 Beach 中转" : nil
    }
    private var item: Film { session.displayed(film.selecting(chosen)) }

    var body: some View {
        ZStack {
            if let url {
                PlayerView(film: item, title: film.title, url: url, isDirect: direct, mode: mode,
                           embyRoute: selected?.route, canFallback: canFallback, onFallback: fallback,
                           startAt: continuation ?? (resume ? (item.state.resume?.seconds ?? 0) : 0),
                           onProgress: save, onClose: close, onRetry: .library(retry),
                           allowSegments: allowSegments, onBypass: bypass,
                           routeAction: routeAction, onSwitchRoute: switchRoute, orientation: orientation,
                           onSelect: changed, onStop: stopped, teardown: session.playerTeardown)
                    .id(attempt)
            } else {
                Color.black.ignoresSafeArea()
                if let error {
                    ContentUnavailableView {
                        Label("无法开始播放", systemImage: "play.slash")
                    } description: { Text(error) } actions: {
                        Button("重试", action: retry)
                        if let routeAction { Button(routeAction, action: switchRoute) }
                        if chosen != nil { Button("切换片源") { choose = true } }
                    }
                } else if !choose {
                    PlaybackLoading(direct: direct, stage: .resolving)
                }
                VStack {
                    HStack {
                        Button("退出播放", systemImage: "xmark", action: close)
                            .labelStyle(.iconOnly).padding()
                        Spacer()
                    }
                    Spacer()
                }
            }
        }
        .sheet(isPresented: $choose) {
            SourceChooser(film: item, current: error == nil ? nil : chosen?.id,
                          position: nil, cancel: {
                choose = false
                if error == nil { close() }
            }) { selected in
                choose = false
                changed(selected, nil, mode, false)
            }
            .interactiveDismissDisabled()
        }
        .playerOrientation(orientation, entry: entry, enabled: session.playerMode == .fullScreen)
        .onDisappear {
            guard let store = session.client.emby else { return }
            let id = playbackID
            let previous = checkIn
            Task {
                await previous?.value
                guard !session.erased else { return }
                await store.finishViewing(id)
            }
        }
        .onAppear { session.registerActivePlayer(playerToken) }
        .onDisappear { session.unregisterActivePlayer(playerToken) }
        .onChange(of: choose) { _, presented in
            if !presented { orientation.recheck() }
        }
        .task { try? await session.loadPlaylists() }
        .task(id: attempt) { [attempt] in
            guard !choose, url == nil else { return }
            let owner = session.playerID
            do {
                if !checkedSources, session.client.emby != nil {
                    let updated = try await session.playbackFilm(film)
                    guard !Task.isCancelled else { return }
                    checkedSources = true
                    film = updated
                    chosen = updated.selectedSource
                    if updated.playbackSources.count > 1 && BeachSource.shouldAsk && updated.explicitSource != true {
                        choose = true
                        return
                    }
                }
                let client = session.client
                let link: URL
                if let source = chosen, let store = client.emby {
                    let plan = EmbyPlaybackPlan(mode: mode, strm: source.strm, after: failedRoute)
                    let next = try await plan.resolve { route in
                        try await store.openStream(source, route: route, links: allowSegments ? session.links : nil)
                    }
                    try Task.checkCancellation()
                    selected = next
                    relay = next.route != .direct
                    link = next.url
                } else if session.client.emby != nil {
                    throw BeachError("当前影片没有可用片源。")
                } else if relay || !film.pointer {
                    link = try await client.playback(film, viaPeach: relay)
                } else {
                    link = try await session.links.resolve(film.id) { try await client.playback(film) }
                }
                // NowPlaying stays mounted across attempts. Its child keeps a
                // separate token until both playback and previews have stopped.
                let ready = await session.waitForPlayerTeardown(timeout: BeachSession.handoffTimeout,
                                                               ignoring: playerToken)
                guard !Task.isCancelled, self.attempt == attempt, !session.erased,
                      session.playerID == owner, session.playing != nil else { return }
                guard ready else { self.error = BeachSession.handoffFailure; return }
                url = link
            } catch {
                if !Task.isCancelled, self.attempt == attempt {
                    self.error = "获取播放地址失败\n" + readableError(error)
                }
            }
        }
    }

    private func close() { session.playing = nil }

    private func switchRoute() {
        relay.toggle()
        if chosen != nil { mode = relay ? .relay : .direct }
        retry()
    }

    private func retry() {
        session.playerMode = .fullScreen
        selected = nil
        failedRoute = nil
        if activeSource != nil { continuation = nil }
        allowSegments = true
        url = nil
        error = nil
        Task {
            await session.links.clear()
            attempt = UUID()
        }
    }

    private func bypass() {
        allowSegments = false
        url = nil
        attempt = UUID()
    }

    private func fallback(_ position: Double) {
        guard canFallback, let selected else { return }
        // The player supplies startAt on startup failure. Once playback
        // advances, a seek to zero must also replace an old bookmark.
        if position.isFinite && position >= 0 { continuation = position }
        failedRoute = selected.route
        self.selected = nil
        allowSegments = true
        relay = true
        url = nil
        error = nil
        attempt = UUID()
    }

    private func changed(_ choice: Film, _ stream: EmbyStream?, _ preference: EmbyPlaybackMode, _ restart: Bool) {
        guard let source = choice.selectedSource else { return }
        film = choice
        checkedSources = stream != nil
        chosen = source
        session.playingSourceID = source.id
        allowSegments = true
        // A route gets its own Emby report, but only an explicit restart
        // or a new player starts a separate viewing.
        if restart {
            playbackID = UUID()
            openingProgressVersion = item.state.versions.progress
            openingPendingPlayback = item.state.pendingPlayback
        }
        mode = preference
        selected = stream
        failedRoute = nil
        continuation = nil
        relay = stream.map { $0.route != .direct } ?? (preference == .relay)
        error = nil
        url = stream?.url
        if stream == nil { attempt = UUID() }
    }

    private func stopped(_ position: Double) {
        guard let source = activeSource else { return }
        activeSource = nil
        let report = activeReport
        activeReport = nil
        checkIn = session.queueStop(source, position: position, report: report, after: checkIn)
    }

    private func save(seconds: Double, duration: Double, ended: Bool, watched: Double, seeks: Int, hours: [Date: Double]) {
        guard duration > 0 else { return }
        let position = ended ? duration : min(seconds, duration)
        let snapshot = item
        session.recordViewing(for: snapshot, hours: hours)
        let id = playbackID
        // Only the first qualified progress sample starts an Emby session.
        let start = activeSource == nil ? chosen : nil
        if let start {
            session.playingSourceID = start.id
            activeSource = start
            activeReport = selected?.report
        }
        checkIn = session.queueProgress(snapshot, start: start, report: activeReport, id: id,
                                        position: position, duration: duration, watched: watched,
                                        seeks: seeks, after: checkIn, openingVersion: openingProgressVersion,
                                        openingPendingPlayback: openingPendingPlayback)
    }
}
