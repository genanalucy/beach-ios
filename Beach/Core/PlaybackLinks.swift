import Foundation

/// One detail screen can warm its own link. Never persist a signed URL.
actor PlaybackLinks {
    private struct Entry {
        let id: Int
        let sourceID: String?
        let preload: Bool
        let nonce: UUID
        let retryOf: UUID?
        let request: Task<URL, Error>
        var ready: URL?
    }
    private enum Consumer { case detail, playback }
    private var current: Entry?
    private var consumers: [UUID: Consumer] = [:]
    private var expiry: Task<Void, Never>?
    private var generation = UUID()
    private var invalidated = false
    private let lifetime: Duration

    init(lifetime: Duration = .seconds(30)) { self.lifetime = lifetime }

    func warmed(_ id: Int, sourceID: String) async -> URL? {
        await previewLink(id, sourceID: sourceID)?.url
    }

    func previewLink(_ id: Int, sourceID: String) async -> (url: URL, nonce: UUID)? {
        guard let entry = current, entry.preload, entry.id == id, entry.sourceID == sourceID,
              let url = try? await result(entry, consumer: .playback) else { return nil }
        return (url, entry.nonce)
    }

    func discardFailedPreview(_ nonce: UUID) {
        // A delayed retry must never clear a newer link, even for the same source.
        guard let entry = current, entry.preload, entry.nonce == nonce, entry.ready != nil else { return }
        clear()
    }

    // Emby already returned the playback info. Reuse a completed link, but
    // don't block on speculative work when we can resolve from that response.
    func readyForPlayback(_ id: Int, sourceID: String, replacingPending: Bool = false) throws -> URL? {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        guard let entry = current, entry.preload, entry.id == id, entry.sourceID == sourceID else { return nil }
        if replacingPending, entry.ready == nil, !consumers.values.contains(.playback) { clear() }
        return entry.ready
    }

    func resolve(_ id: Int, sourceID: String? = nil, preload: Bool = false,
                 fetch: @escaping @Sendable () async throws -> URL) async throws -> URL {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        let consumer: Consumer = preload ? .detail : .playback
        var retryOf: UUID?
        if let entry = current, entry.id == id, entry.sourceID == sourceID {
            do { return try await result(entry, consumer: consumer) }
            catch {
                // A server may supply a link only for actual playback. Retry a
                // failed preload once, never after a clear or source switch.
                guard entry.preload, !preload, !Task.isCancelled else { throw error }
                if let next = current, next.retryOf == entry.nonce {
                    return try await result(next, consumer: .playback)
                }
                guard generation == entry.nonce, current == nil else { throw error }
                retryOf = entry.nonce
            }
        }
        if preload, consumers.values.contains(.playback) { throw CancellationError() }
        clear()
        let entry = Entry(id: id, sourceID: sourceID, preload: preload, nonce: generation, retryOf: retryOf, request: Task {
            try Task.checkCancellation()
            return try await fetch()
        })
        current = entry
        return try await result(entry, consumer: consumer)
    }

    private func result(_ entry: Entry, consumer: Consumer) async throws -> URL {
        let token = UUID()
        consumers[token] = consumer
        defer {
            if Task.isCancelled { cancel(token) }
            else { consumers[token] = nil }
        }
        try Task.checkCancellation()
        let response = await withTaskCancellationHandler {
            await entry.request.result
        } onCancel: {
            Task { await self.cancel(token) }
        }
        guard current?.nonce == entry.nonce else { throw CancellationError() }
        switch response {
        case .success(let url):
            try Task.checkCancellation()
            if current?.ready == nil {
                current?.ready = url
                let delay = lifetime
                let nonce = entry.nonce
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    await self?.expire(nonce)
                }
            }
            return url
        case .failure(let error):
            current = nil
            throw error
        }
    }

    private func cancel(_ token: UUID) {
        guard consumers.removeValue(forKey: token) != nil else { return }
        if consumers.isEmpty, let current, current.ready == nil { clear() }
    }

    private func expire(_ nonce: UUID) {
        if current?.nonce == nonce { clear() }
    }

    func clear() {
        generation = UUID()
        expiry?.cancel()
        expiry = nil
        current?.request.cancel()
        current = nil
        consumers.removeAll()
    }

    func invalidate() {
        invalidated = true
        clear()
    }
}
