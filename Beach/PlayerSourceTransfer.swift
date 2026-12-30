import Foundation
import MobileVLCKit

enum PlaybackDecoder {
    static let compatibilityKey = "beach.play.softwareDecoder"

    static func configure(_ media: VLCMedia, cacheMS: Int) {
        media.addOption(":network-caching=\(max(0, cacheMS))")
        media.addOption(":no-input-fast-seek")
        if UserDefaults.standard.bool(forKey: compatibilityKey) {
            media.addOption(":no-videotoolbox")
        }
    }
}

enum SourceProbeError: Error { case unreachable, cannotSeek }

struct SwitchError: Identifiable {
    let id = UUID()
    let request: SourceTransfer
    let restart: Bool
    let detail: String?
}

/// Keep the old player paused until the replacement actually decodes at the requested time.
@MainActor
final class SourceTransfer: Identifiable {
    let id = UUID()
    let source: BeachSource
    let choice: Film?
    let target: Double
    let restart: Bool
    let wasPlaying: Bool
    let mode: EmbyPlaybackMode
    var relay: Bool { mode == .relay }
    let player: PlaybackEngine
    private(set) var stream: VideoPlayback?
    private(set) var firstPicture = FirstPicture()
    private var cancelled = false
    private var preparation: Task<EmbyStream, Error>?

    init(source: BeachSource, target: Double, restart: Bool, wasPlaying: Bool, mode: EmbyPlaybackMode,
         kernel: PlaybackKernel, choice: Film? = nil) {
        player = PlaybackEngine(kernel: kernel)
        self.source = source
        self.choice = choice
        self.target = target
        self.restart = restart
        self.wasPlaying = wasPlaying
        self.mode = mode
    }

    func abort() {
        guard !cancelled else { return }
        cancelled = true
        preparation?.cancel()
        stream?.stop()
        stream = nil
        player.stop()
    }

    func restoreAudio() {
        player.setMuted(false)
    }

    func prepare(session: BeachSession, film: Film, cacheMS: Int) async throws -> EmbyStream {
        guard !cancelled, !session.erased, !Task.isCancelled else { throw CancellationError() }
        // The cancel button and the timeout can fire before SwiftUI replaces its view task.
        let task = Task { try await resolve(session: session, film: film, cacheMS: cacheMS) }
        preparation = task
        defer { preparation = nil }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            guard !cancelled, !session.erased, !Task.isCancelled else { throw CancellationError() }
            return result
        } onCancel: { task.cancel() }
    }

    private func resolve(session: BeachSession, film: Film, cacheMS: Int) async throws -> EmbyStream {
        guard SourceSeekDecision.at(target, duration: source.duration, seekable: nil) == .verify else {
            throw SourceProbeError.cannotSeek
        }
        guard let store = session.client.emby else { throw SourceProbeError.unreachable }
        let plan = EmbyPlaybackPlan(mode: mode, strm: source.strm)
        return try await plan.resolve { route in
            guard !cancelled, !session.erased else { throw CancellationError() }
            let result = try await store.openStream(source, route: route)
            try Task.checkCancellation()
            guard !cancelled, !session.erased else { throw CancellationError() }
            do {
                try await verify(result, session: session, film: film, cacheMS: cacheMS)
                try Task.checkCancellation()
                guard !cancelled else { throw CancellationError() }
                return result
            } catch {
                guard !cancelled else { throw CancellationError() }
                stream?.stop()
                stream = nil
                player.stop(detach: false)
                if session.erased || Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
    }

    private func verify(_ result: EmbyStream, session: BeachSession, film: Film, cacheMS: Int) async throws {
        let url = result.url
        let relay = result.route != .direct
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let candidate = result.route.hls ? nil : try await session.videos.open(url: url, film: film.selecting(source), direct: !relay)
        guard !Task.isCancelled, !cancelled, !session.erased else { candidate?.stop(); throw CancellationError() }
        stream = candidate
        player.open(stream?.url ?? url, direct: source.strm && !relay, cacheMS: cacheMS, muted: true)
        let origin = ProcessInfo.processInfo.systemUptime
        firstPicture.start(at: origin)
        player.start()
        var ready = false
        var probe = RelayProbe(target: target)
        while true {
            try await Task.sleep(for: .milliseconds(firstPicture.milliseconds == nil ? 50 : 100))
            guard !cancelled, !session.erased else { throw CancellationError() }
            if player.failed || player.ended || (ready && player.vlc?.state == .stopped) {
                throw SourceProbeError.unreachable
            }
            if player.isPlaying && !ready {
                player.setMuted(true)
                ready = true
            }
            let duration = player.duration
            if duration > 0 && target >= duration { throw SourceProbeError.cannotSeek }
            let now = ProcessInfo.processInfo.systemUptime
            let displayed = player.displayed
            firstPicture.sample(displayed: displayed, at: now)
            let action = probe.sample(elapsed: now - origin,
                                      playing: player.isPlaying, seekable: player.isSeekable,
                                      position: player.position,
                                      frames: displayed)
            switch action {
            case .wait: continue
            case .seek:
                player.mpv?.seek(target)
                player.vlc?.time = VLCTime(int: Int32(min(Double(Int32.max), target * 1000)))
            case .ready:
                if !wasPlaying { player.pause() }
                return
            case .cannotSeek: throw SourceProbeError.cannotSeek
            case .unreachable: throw SourceProbeError.unreachable
            }
        }
    }
}
