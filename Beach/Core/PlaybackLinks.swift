import Foundation

/// One detail screen can warm its own link. Never persist a signed URL.
actor PlaybackLinks {
    private struct Entry {
        let id: Int
        let sourceID: String?
        let preload: Bool
        let nonce: UUID
        let retryOf: UUID?
        let request: Task<Void, Never>
        var ready: URL?
    }
    private enum Consumer { case detail, playback }
    private var current: Entry?
    private var consumers: [UUID: (kind: Consumer, reply: CheckedContinuation<URL, Error>)] = [:]
    private var hasPlayer: Bool { consumers.values.contains { $0.kind == .playback } }
    private var expiry: Task<Void, Never>?
    private var generation = UUID()
    private var invalidated = false
    private let lifetime: Duration

    init(lifetime: Duration = .seconds(30)) { self.lifetime = lifetime }

    #if DEBUG
    var inFlightConsumers: Int { consumers.count }
    #endif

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

    func preloadNonce(_ id: Int, sourceID: String) throws -> UUID? {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        guard let entry = current, entry.preload, entry.id == id, entry.sourceID == sourceID else { return nil }
        return entry.nonce
    }

    // A late playback response must not evict a newer preload of the same version.
    func validatePreload(_ nonce: UUID?, against active: URL?) throws {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        guard let nonce, let entry = current, entry.nonce == nonce else { return }
        if let active, entry.ready == active { return }
        clear()
    }

    func resolve(_ id: Int, sourceID: String? = nil, preload: Bool = false,
                 fetch: @escaping @Sendable () async throws -> URL) async throws -> URL {
        guard !invalidated, !Task.isCancelled else { throw CancellationError() }
        let consumer: Consumer = preload ? .detail : .playback
        if let entry = current, entry.id == id, entry.sourceID == sourceID {
            do { return try await result(entry, consumer: consumer) }
            catch {
                // A server may supply a link only for actual playback. Retry a
                // failed preload once, never after a clear or source switch.
                guard entry.preload, !preload, !Task.isCancelled else { throw error }
                if let next = current, next.retryOf == entry.nonce,
                   next.id == entry.id, next.sourceID == entry.sourceID {
                    return try await result(next, consumer: .playback)
                }
                guard generation == entry.nonce, current == nil else { throw error }
            }
        }
        if preload, hasPlayer { throw CancellationError() }
        // A new player can arrive after a failed preload but before the
        // original waiters resume. They should all join that same retry.
        let retryOf = !preload && current == nil ? generation : nil
        clear()
        let nonce = generation
        let entry = Entry(id: id, sourceID: sourceID, preload: preload, nonce: nonce, retryOf: retryOf, request: Task {
            do {
                try Task.checkCancellation()
                finish(nonce, .success(try await fetch()))
            } catch {
                finish(nonce, .failure(error))
            }
        })
        current = entry
        return try await result(entry, consumer: consumer)
    }

    private func result(_ entry: Entry, consumer: Consumer) async throws -> URL {
        if let url = entry.ready {
            try Task.checkCancellation()
            return url
        }
        let token = UUID()
        // Each waiter can leave independently while the shared fetch runs.
        let url = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                consumers[token] = (consumer, reply)
            }
        } onCancel: {
            Task { await self.cancel(token) }
        }
        try Task.checkCancellation()
        guard current?.nonce == entry.nonce else { throw CancellationError() }
        return url
    }

    private func finish(_ nonce: UUID, _ response: Result<URL, Error>) {
        guard current?.nonce == nonce else { return }
        switch response {
        case .success(let url):
            current?.ready = url
            let delay = lifetime
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                await self?.expire(nonce)
            }
        case .failure:
            current = nil
        }
        for consumer in consumers.values { consumer.reply.resume(with: response) }
        consumers.removeAll()
    }

    private func cancel(_ token: UUID) {
        guard let consumer = consumers.removeValue(forKey: token) else { return }
        consumer.reply.resume(throwing: CancellationError())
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
        for consumer in consumers.values { consumer.reply.resume(throwing: CancellationError()) }
        consumers.removeAll()
    }

    func invalidate() {
        invalidated = true
        clear()
    }
}
