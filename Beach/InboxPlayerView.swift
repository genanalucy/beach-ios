import SwiftUI

@MainActor
struct InboxPlayerErrors: View {
    let item: InboxItem

    var body: some View {
        if item.failure != nil || item.task.promotionFailed {
            VStack(spacing: 4) {
                if let failure = item.failure { Text(failure) }
                if item.task.promotionFailed { Text(item.task.errorMessage) }
            }
            .font(.callout).multilineTextAlignment(.center).lineLimit(3)
            .padding(8).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal)
            .allowsHitTesting(false)
        }
    }
}

@MainActor
struct InboxPlayerView: View {
    let item: InboxItem
    private let onClose: (() -> Void)?
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("beach.ui.entry") private var entry = "landscape"
    @StateObject private var orientation = PlayerOrientation()
    @State private var currentStream: InboxStream
    @State private var attempt = 0
    @State private var readyToPlay = false
    @State private var loadingError: String?
    @State private var resumePosition: Double? = nil

    init(item: InboxItem, stream: InboxStream, onClose: (() -> Void)? = nil) {
        self.item = item
        self.onClose = onClose
        _currentStream = State(initialValue: stream)
    }

    private var allowFloating: Bool { onClose != nil && session != nil }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private var polling: Bool { phase == .active && item.task.needsRefresh }

    private var film: Film {
        let task = item.task
        let metadata = task.metadata
        let key = "inbox:\(task.id)"
        let source = BeachSource(id: key, library: "链接", itemID: key, mediaID: key,
                                 name: task.title, width: nil, height: nil,
                                 duration: metadata.runtimeSeconds.map { Double($0) }, ltx: false, strm: true)
        return Film(id: beachID(key), name: task.videoFilename.isEmpty ? task.title : task.videoFilename,
                    catalogTitle: task.title, originalTitle: metadata.originalTitle, location: nil, isStrm: true,
                    duration: source.duration, coverKey: nil, hasThumb: nil,
                    hasLocalPoster: nil, tags: metadata.tags, performers: metadata.actors, code: metadata.code,
                    studio: metadata.studio, releaseDate: metadata.releaseDate ?? metadata.year, series: metadata.series,
                    embySources: [source])
    }

    var body: some View {
        ZStack {
            if readyToPlay {
                PlayerView(film: film, title: item.task.title, url: currentStream.url, isDirect: true, mode: .direct,
                           embyRoute: nil, canFallback: false, onFallback: { _ in }, startAt: resumePosition ?? 0,
                           onProgress: { position, _, completed, _, _, _ in
                               resumePosition = completed ? 0 : position
                           }, onClose: close, onRetry: retry, allowSegments: false, onBypass: {},
                           routeAction: nil, onSwitchRoute: {}, orientation: orientation,
                           onSelect: { _, _, _, _ in }, onStop: { _ in },
                           customUserAgent: currentStream.userAgent, inboxItem: item,
                           pendingStart: resumePosition, allowFloating: allowFloating)
                    .id(attempt)
            } else {
                Color.black.ignoresSafeArea()
                if let loadingError {
                    ContentUnavailableView {
                        Label("无法开始播放", systemImage: "play.slash")
                    } description: {
                        Text(loadingError)
                        InboxPlayerErrors(item: item)
                    } actions: {
                        VStack(spacing: 12) {
                            Button("重试", action: retry)
                                .disabled(item.busy || item.deleted || !item.task.playable)
                            InboxTaskActions(item: item, onDeleted: close)
                                .buttonStyle(.bordered)
                        }
                    }
                } else {
                    PlaybackLoading(direct: true, stage: .resolving)
                }
                Button("退出播放", systemImage: "xmark", action: close)
                    .disabled(item.busy)
                    .labelStyle(.iconOnly).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .interactiveDismissDisabled()
        .playerOrientation(orientation, entry: entry, enabled: !allowFloating || session?.playerMode == .fullScreen)
        .task(id: attempt) { await start() }
        .task(id: polling) { if polling { await item.poll() } }
    }

    private func retry() {
        if allowFloating { session?.playerMode = .fullScreen }
        readyToPlay = false
        loadingError = nil
        attempt += 1
    }

    private func start() async {
        guard !readyToPlay, !item.deleted else { return }
        do {
            if attempt == 0 {
                try currentStream.validate()
            } else {
                let refreshed = try await item.client.stream(id: item.task.id)
                guard !Task.isCancelled, !item.deleted else { return }
                currentStream = refreshed
            }
            if attempt > 0 { await session?.waitForPlayerTeardown() }
            guard !Task.isCancelled, !item.deleted, session?.erased != true, session?.playing == nil else { return }
            readyToPlay = true
        } catch {
            if !Task.isCancelled { loadingError = readableError(error) }
        }
    }
}
