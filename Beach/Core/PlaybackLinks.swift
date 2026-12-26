import Foundation

/// One detail screen can warm its own link. Never persist a signed URL.
actor PlaybackLinks {
    private struct Entry {
        let id: Int
        let sourceID: String?
        let preload: Bool
        let nonce: UUID
        let request: Task<URL, Error>
    }
    private var current: Entry?
    private var expiry: Task<Void, Never>?
    private let lifetime: Duration

    init(lifetime: Duration = .seconds(30)) { self.lifetime = lifetime }

    func warmed(_ id: Int, sourceID: String) async -> URL? {
        guard let entry = current, entry.preload, entry.id == id, entry.sourceID == sourceID else { return nil }
        return try? await entry.request.value
    }

    func resolve(_ id: Int, sourceID: String? = nil, preload: Bool = false,
                 fetch: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let entry = current, entry.id == id, entry.sourceID == sourceID {
            do { return try await entry.request.value }
            catch {
                // Some servers only supply a direct URL for an actual playback request.
                guard entry.preload, !preload, !entry.request.isCancelled, !Task.isCancelled else { throw error }
                if let next = current, next.nonce != entry.nonce {
                    guard next.id == id, next.sourceID == sourceID else { throw error }
                    return try await next.request.value
                }
            }
        }
        clear()
        let entry = Entry(id: id, sourceID: sourceID, preload: preload, nonce: UUID(), request: Task { try await fetch() })
        current = entry
        do {
            let url = try await entry.request.value
            if current?.nonce == entry.nonce {
                let delay = lifetime
                let nonce = entry.nonce
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    await self?.expire(nonce)
                }
            }
            return url
        } catch {
            // The request already failed. Cancelling it here would also suppress
            // the retry of a playback caller waiting on this preload.
            if current?.nonce == entry.nonce { current = nil }
            throw error
        }
    }

    private func expire(_ nonce: UUID) {
        if current?.nonce == nonce { clear() }
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
        current?.request.cancel()
        current = nil
    }
}
