import Foundation
import Network

final class VideoPlayback: Sendable {
    let url: URL
    let feed: VideoFeed
    private let server: VideoLoopback

    init(feed: VideoFeed, wifiOnly: Bool = false) async throws {
        self.feed = feed
        let listener = VideoLoopback(total: feed.total, mime: feed.mime) { try await feed.readRange($0, wifiOnly: wifiOnly) }
        server = listener
        url = try await listener.start()
    }

    func stop() {
        server.stop()
        Task { [feed] in await feed.stop() }
    }

    deinit { stop() }
}

/// One per signed-in account. Keep the prepared transport only long enough
/// for a tap on Play to claim it. No URL is written to the disk index.
actor VideoPipeline {
    private struct Preparation {
        let url: URL
        let source: String
        let id = UUID()
        let task: Task<VideoFeed, Error>
    }

    private let namespace: String
    private let makeHTTP: @Sendable (URL) -> VideoHTTP
    private let network: NWPathMonitor
    private var warmReads: [UUID: (library: String?, cellular: Bool, task: Task<Void, Never>)] = [:]
    private var prepared: Preparation?
    private var opening: [UUID: (preview: Bool, task: Task<VideoPlayback?, Never>)] = [:]
    private var expiry: Task<Void, Never>?
    private var generation = UUID()
    private var invalidated = false
    private var warming = UUID()
    private var playing: [WeakPlayback] = []
    private var previews: [WeakPlayback] = []
    private var previewGeneration = UUID()
    private final class WeakPlayback {
        weak var value: VideoPlayback?
        let identity: String?
        init(_ value: VideoPlayback, identity: String? = nil) {
            self.value = value
            self.identity = identity
        }
    }

    init(namespace: String, makeHTTP: @escaping @Sendable (URL) -> VideoHTTP = { VideoHTTP(url: $0) }) {
        self.namespace = namespace
        self.makeHTTP = makeHTTP
        let monitor = NWPathMonitor()
        network = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { await self?.recheckWarmReads() }
        }
        monitor.start(queue: DispatchQueue(label: "app.beach.video.network"))
    }

    deinit {
        network.cancel()
        expiry?.cancel()
        prepared?.task.cancel()
    }

    private var prefs: VideoPreferences { VideoPreferences(namespace: namespace) }
    private var metered: Bool {
        let path = network.currentPath
        return path.status != .satisfied || path.usesInterfaceType(.cellular) || path.isExpensive
    }

    func allowsLink(_ library: String?) -> Bool {
        !invalidated && prefs.allowsLink(libraryID: library, cellular: metered)
    }

    private func prepare(url: URL, source: String, film: Film, wifiOnly: Bool,
                         disk: VideoDisk? = .shared) -> Preparation {
        let task = Task { [namespace, makeHTTP] in
            let http = makeHTTP(url)
            let probe = try await http.get(offset: 0, length: 16 * 1024, wifiOnly: wifiOnly, probe: true)
            try Task.checkCancellation()
            return try VideoFeed(http: http, probe: probe, namespace: namespace, source: source,
                                 title: film.title, disk: disk, filmID: film.id)
        }
        return Preparation(url: url, source: source, task: task)
    }

    private func identity(_ film: Film, direct: Bool) -> String {
        (direct ? "direct:" : "server:") + (film.selectedSource?.id ?? "film:\(film.id)")
    }

    private func allowsWarmRead(library: String?, cellular: Bool) -> Bool {
        let path = network.currentPath
        return !invalidated && path.status == .satisfied && !path.isConstrained &&
            cellular == (path.usesInterfaceType(.cellular) || path.isExpensive) &&
            prefs.allowsDetail(libraryID: library, cellular: cellular)
    }

    private func recheckWarmReads() {
        for read in warmReads.values where !allowsWarmRead(library: read.library, cellular: read.cellular) {
            read.task.cancel()
        }
    }

    func warm(url: URL, film: Film) async {
        let library = film.selectedSource?.libraryID
        let cellular = metered
        guard !Task.isCancelled, allowsWarmRead(library: library, cellular: cellular) else { return }
        // A tap on Play or another detail can supersede this request during the disk check.
        warming = UUID()
        let token = warming
        guard await VideoDisk.shared.canPrefetch(), token == warming, !Task.isCancelled else { return }
        await discard()
        guard !Task.isCancelled, token == warming, allowsWarmRead(library: library, cellular: cellular) else { return }
        let item = prepare(url: url, source: identity(film, direct: true), film: film, wifiOnly: !cellular)
        prepared = item
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await self?.discard(id: item.id)
        }
        await withTaskCancellationHandler {
            guard let feed = try? await item.task.value, prepared?.id == item.id, !Task.isCancelled else { return }
            let changes = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                Task { await self?.recheckWarmReads() }
            }
            defer { NotificationCenter.default.removeObserver(changes) }
            guard allowsWarmRead(library: library, cellular: cellular) else { return }
            // A player or preview can claim the feed without reading its first
            // block. Cancel just this reader and let the feed keep active peers.
            let read = Task { _ = try? await feed.read(0, speculative: true, wifiOnly: !cellular) }
            warmReads[item.id] = (library, cellular, read)
            await read.value
            warmReads[item.id] = nil
        } onCancel: {
            Task { await self.discard(id: item.id) }
        }
    }

    private func discard(id: UUID? = nil) async {
        if let id { warmReads[id]?.task.cancel() }
        guard let item = prepared, id == nil || item.id == id else { return }
        prepared = nil
        expiry?.cancel()
        expiry = nil
        item.task.cancel()
        if let feed = try? await item.task.value { await feed.stop() }
    }

    func open(url: URL, film: Film, direct: Bool) async throws -> VideoPlayback? {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        warming = UUID()
        let token = generation
        // Keep Emby range reads independent of disk caching and never prefetch them.
        let relay = !direct && film.selectedSource != nil
        guard relay || (prefs.enabled && (!metered || prefs.cellularBytes > 0)),
              !["m3u8", "mpd"].contains(url.pathExtension.lowercased()) else {
            await discard()
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            return nil
        }
        let source = identity(film, direct: direct)
        let item: Preparation
        if let warm = prepared, warm.url == url, warm.source == source {
            item = warm
            prepared = nil
            expiry?.cancel()
            expiry = nil
        } else {
            await discard()
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            item = prepare(url: url, source: source, film: film, wifiOnly: false,
                           disk: relay ? nil : .shared)
        }
        return try await start(item, token: token, preview: false, wifiOnly: false)
    }

    // Borrow only the loopback URL. The player retains ownership of the stream.
    func activePreviewURL(for film: Film, direct: Bool) -> URL? {
        let key = identity(film, direct: direct)
        return playing.last { $0.identity == key && $0.value != nil }?.value?.url
    }

    /// Independent lifetime from the floating player. Only demand reads, never sequential prefetch.
    func openPreview(url: URL, film: Film) async throws -> VideoPlayback? {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        let settings = prefs
        let library = film.selectedSource?.libraryID
        let path = network.currentPath
        guard settings.allowsDetail(libraryID: library, cellular: metered),
              !path.isConstrained, !["m3u8", "mpd"].contains(url.pathExtension.lowercased()) else { return nil }
        let token = previewGeneration
        let wifiOnly = !settings.allowsDetail(libraryID: library, cellular: true)
        let source = identity(film, direct: true)
        let item: Preparation
        if let warm = prepared, warm.url == url, warm.source == source {
            prepared = nil
            expiry?.cancel()
            expiry = nil
            item = warm
        } else {
            item = prepare(url: url, source: source, film: film, wifiOnly: wifiOnly)
        }
        return try await start(item, token: token, preview: true, wifiOnly: wifiOnly)
    }

    // Once claimed, a warm probe belongs to the opening player until the loopback is ready.
    private func start(_ item: Preparation, token: UUID, preview: Bool, wifiOnly: Bool) async throws -> VideoPlayback? {
        let task = Task<VideoPlayback?, Never> {
            await withTaskCancellationHandler {
                guard let feed = try? await item.task.value else { return nil }
                guard !Task.isCancelled, let stream = try? await VideoPlayback(feed: feed, wifiOnly: wifiOnly) else {
                    await feed.stop()
                    return nil
                }
                return stream
            } onCancel: { item.task.cancel() }
        }
        opening[item.id] = (preview, task)
        defer { opening[item.id] = nil }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        // Only ordinary probe failures may fall back to the original URL.
        guard !Task.isCancelled, token == (preview ? previewGeneration : generation) else {
            result?.stop()
            throw CancellationError()
        }
        guard let stream = result else { return nil }
        if preview {
            previews.removeAll { $0.value == nil }
            previews.append(WeakPlayback(stream))
        } else {
            playing.removeAll { $0.value == nil }
            playing.append(WeakPlayback(stream, identity: item.source))
        }
        return stream
    }

    func didDisplay(filmID: Int, stream: VideoPlayback?) async throws {
        guard !invalidated else { throw CancellationError() }
        try Task.checkCancellation()
        let key = stream?.feed.key
        do {
            try await VideoDisk.shared.didDisplay(namespace: namespace, filmID: filmID, key: key)
        } catch {
            // A cleanup failure must not lock playback in the pre-launch state.
            if !Task.isCancelled { await stream?.feed.confirmPlayback() }
            throw error
        }
        await stream?.feed.confirmPlayback()
    }

    func sample(_ stream: VideoPlayback, position: Double, duration: Double, active: Bool,
                scrubbing: Bool) async -> VideoSnapshot {
        let settings = prefs
        let cellular = metered
        let path = network.currentPath
        let available = active && settings.enabled && path.status == .satisfied && !path.isConstrained
        let bytes = cellular ? settings.cellularBytes : settings.wifiBytes
        // Keep the next playback block warm during a drag, without racing a
        // large speculative download against the preview reader.
        let limit = scrubbing ? min(bytes, VideoDisk.chunkSize * 2) : bytes
        return await stream.feed.sample(position: position, duration: duration, limit: available ? limit : 0,
                                        wifiOnly: !cellular, save: settings.enabled && bytes > 0)
    }

    func invalidate() async {
        invalidated = true
        network.cancel()
        await cancel()
    }

    func cancel(includePreviews: Bool = true) async {
        warming = UUID()
        generation = UUID()
        for entry in opening.values where includePreviews || !entry.preview { entry.task.cancel() }
        var streams = playing.compactMap(\.value)
        playing.removeAll()
        if includePreviews {
            previewGeneration = UUID()
            streams += previews.compactMap(\.value)
            previews.removeAll()
        }
        await discard()
        for stream in streams {
            stream.stop()
            await stream.feed.stop()
        }
    }
}
