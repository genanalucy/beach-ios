import Foundation

/// All routes owned by an engine share the same teardown callbacks.
@MainActor
final class PlaybackStops {
    // A queued seek can still be using this route when stop is requested.
    let vlcQueue = DispatchQueue(label: "app.beach.playback.vlc", qos: .userInitiated)
    private var pending: Set<UUID> = []
    private var waiters: [@MainActor () -> Void] = []

    func begin() -> @MainActor @Sendable () -> Void {
        let id = UUID()
        pending.insert(id)
        return { [self] in
            guard pending.remove(id) != nil, pending.isEmpty else { return }
            let callbacks = waiters
            waiters.removeAll()
            callbacks.forEach { $0() }
        }
    }

    func whenStopped(_ completion: (@MainActor () -> Void)?) {
        guard let completion else { return }
        if pending.isEmpty { completion() }
        else { waiters.append(completion) }
    }

    func stopVLC(started: Bool, close: @escaping @Sendable () -> Void,
                 release: @escaping @MainActor @Sendable () -> Void) {
        guard started else { release(); return }
        let finish = begin()
        Self.closeVLC(on: vlcQueue, close: close) {
            release()
            finish()
        }
    }

    static func closeVLC(on queue: DispatchQueue, close: @escaping @Sendable () -> Void,
                         release: @escaping @MainActor @Sendable () -> Void) {
        // In 3.6.0 only set_media queues MediaChanged, which can take the input
        // lock on main. Both owners have finished assigning media and removed
        // route observers. Drain those callbacks before stop holds that lock.
        DispatchQueue.main.async {
            queue.async {
                close()
                DispatchQueue.main.async(execute: release)
            }
        }
    }
}
