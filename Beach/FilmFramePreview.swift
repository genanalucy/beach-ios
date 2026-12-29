import SwiftUI

struct FilmFramePreview: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.scenePhase) private var phase
    @AppStorage(FrameTimeline.enabledKey) private var fullTimeline = FrameTimeline.enabledByDefault
    @AppStorage(FrameTimeline.intervalKey) private var frameInterval = FrameTimeline.defaultInterval
    let film: Film
    let source: BeachSource
    let duration: Double
    @State private var direct: Bool?
    @State private var url: URL?
    @State private var stream: VideoPlayback?
    @State private var attempt = 0
    @State private var borrowedLink: UUID?
    @State private var loadFailure: String?
    @State private var error: String?
    @State private var start: ViewingMark?

    private struct Request: Equatable {
        let direct: Bool?
        let attempt: Int
        let playerID: UUID?
    }

    private var request: Request {
        let active = fullTimeline && phase == .active &&
            (session.playing == nil || session.playerMode != .fullScreen)
        let matching = session.playing?.id == film.id && session.playingSourceID == source.id
        return Request(direct: active ? direct : nil, attempt: attempt,
                       playerID: matching && attempt == 0 ? session.playerID : nil)
    }

    var body: some View {
        Group {
            if let timeline = FrameTimeline(duration: duration, interval: frameInterval) {
                if let direct, let url {
                    FrameBrowser(film: film, source: source, url: url, direct: direct, timeline: timeline,
                                 reload: reload) { time in
                        start = ViewingMark(id: UUID(), date: Date(), filmID: film.id, sourceID: source.id,
                                            title: film.title, position: time)
                    }
                    .id(url)
                    .id(frameInterval)
                    .toolbar {
                        Button("切换线路", systemImage: "arrow.triangle.swap") {
                            chooseRoute()
                        }
                    }
                } else if let loadFailure {
                    VStack(spacing: 16) {
                        Text(loadFailure).font(.subheadline)
                        Button("重试", systemImage: "arrow.clockwise", action: reload)
                        Button("切换线路", systemImage: "arrow.triangle.swap", action: chooseRoute)
                    }.padding()
                } else if direct != nil {
                    ProgressView("正在打开片源")
                } else {
                    VStack(spacing: 18) {
                        Text(source.displayName).font(.headline)
                        Text("按需读取视频画面，可能消耗额外流量。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if source.strm {
                            Button("直链预览", systemImage: "film") { direct = true }.buttonStyle(.borderedProminent)
                        }
                        Button("经 Emby 预览原片", systemImage: "server.rack") { direct = false }
                            .buttonStyle(.bordered)
                    }.padding()
                }
            } else {
                ContentUnavailableView("暂无片源时长", systemImage: "clock",
                                       description: Text("请在播放后打开全片画面。"))
            }
        }
        .navigationTitle("全片画面")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) { await open(request) }
        .onDisappear { close() }
        .task(id: start?.id) {
            guard let start else { return }
            do { try await session.playMark(start) }
            catch { if !Task.isCancelled { self.error = readableError(error) } }
            if !Task.isCancelled { self.start = nil }
        }
        .alert("操作未完成", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func close() {
        stream?.stop()
        stream = nil
        url = nil
    }

    private func chooseRoute() {
        close()
        loadFailure = nil
        direct = nil
        attempt = 0
        borrowedLink = nil
    }

    private func reload() {
        close()
        loadFailure = nil
        attempt += 1
    }

    private func open(_ selected: Request) async {
        guard !Task.isCancelled, selected == request else { return }
        close()
        guard let direct = selected.direct, loadFailure == nil, let store = session.client.emby else { return }
        do {
            if selected.attempt > 0, let failed = borrowedLink {
                await session.links.discardFailedPreview(failed)
                guard !Task.isCancelled, request == selected else { return }
            }
            borrowedLink = nil
            if selected.playerID != nil,
               let local = await session.videos.activePreviewURL(for: film.selecting(source), direct: direct) {
                guard !Task.isCancelled, request == selected else { return }
                url = local
                return
            }
            let link: URL
            if direct, selected.attempt == 0, let warm = await session.links.previewLink(film.id, sourceID: source.id) {
                guard !Task.isCancelled, request == selected else { return }
                borrowedLink = warm.nonce
                link = warm.url
            } else {
                link = try await store.previewURL(for: source, direct: direct)
            }
            try Task.checkCancellation()
            let preview = direct ? try await session.videos.openPreview(url: link, film: film.selecting(source)) : nil
            guard !Task.isCancelled, request == selected else { preview?.stop(); return }
            stream = preview
            url = preview?.url ?? link
        } catch {
            guard !Task.isCancelled, request == selected else { return }
            loadFailure = readableError(error)
        }
    }
}
