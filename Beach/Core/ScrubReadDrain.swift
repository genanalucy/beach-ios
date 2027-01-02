import Foundation

enum ScrubPreviewPolicy {
    struct Warmup {
        private var deadline: ContinuousClock.Instant?

        mutating func waitUntil(cached: Bool, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
            let end = deadline ?? now.advanced(by: .milliseconds(140))
            deadline = end
            return !cached && now < end ? end : nil
        }
    }

    static func idleTimeout(for url: URL) -> Duration? {
        url.isFileURL || url.host == "127.0.0.1" ? nil : .seconds(20)
    }

    enum Seek { case keyframe, exact, skip }

    static func seek(target: Double, settled: Bool, attempted: Double?, displayed: Double?) -> Seek {
        if let displayed, abs(displayed - target) <= (settled ? 0.04 : 0.25) { return .skip }
        guard attempted == target else { return .keyframe }
        guard settled else { return .skip }
        if let displayed, abs(displayed - target) <= 8 { return .skip }
        return .exact
    }
}

protocol ScrubImageGenerator {
    associatedtype Request: Sendable
    associatedtype Frame: Sendable
    func generate(_ request: Request, completion: @escaping @Sendable (Frame?) -> Void)
    func cancel()
}

/// Own the continuation here so a cancelled AVFoundation request cannot keep
/// the reader alive if the generator never calls its completion handler.
actor NativeScrubReader<Generator: ScrubImageGenerator> {
    private let makeGenerator: @Sendable () -> Generator
    private var generator: Generator?
    private var closed = false
    private var pending: (id: UUID, reply: CheckedContinuation<Generator.Frame?, Never>)?

    init(makeGenerator: @escaping @Sendable () -> Generator) {
        self.makeGenerator = makeGenerator
    }

    func read(_ request: Generator.Request) async -> Generator.Frame? {
        guard !closed, pending == nil, !Task.isCancelled else { return nil }
        if generator == nil { generator = makeGenerator() }
        guard let generator else { return nil }
        let id = UUID()
        return await withCheckedContinuation { reply in
            pending = (id, reply)
            generator.generate(request) { [weak self] frame in
                Task { await self?.complete(id, frame) }
            }
        }
    }

    private func complete(_ id: UUID, _ frame: Generator.Frame?) {
        guard let pending, pending.id == id else { return }
        self.pending = nil
        pending.reply.resume(returning: frame)
    }

    func stop() {
        closed = true
        if let pending { complete(pending.id, nil) }
        generator?.cancel()
        generator = nil
    }
}

/// Tracks work detached by an earlier hide, timeout or reset.
struct ScrubReadDrain {
    private(set) var completion: Task<Void, Never>?

    mutating func stopNative(_ stop: @escaping @Sendable () async -> Void) {
        let previous = completion
        completion = Task.detached(priority: .userInitiated) {
            await stop()
            await previous?.value
        }
    }

    mutating func cancel(_ read: Task<Void, Never>, native: Bool) {
        if native {
            // The reader is detached and its serial invalidated before cancellation.
            // Wait for stopNative, not a late image callback. Even cancel() may
            // run a blocking AVFoundation cancellation handler synchronously.
            Task.detached(priority: .userInitiated) { read.cancel() }
            return
        }
        let previous = completion
        completion = Task.detached(priority: .userInitiated) {
            read.cancel()
            await previous?.value
            await read.value
        }
    }
}
