import Foundation

/// An MP4 index can take longer than the normal startup deadline on a slow link.
struct RelayStartup {
    private var lastBytes: Int64 = 0
    private var lastProgress: Double = 0
    private var decodingSince: Double?

    mutating func expired(elapsed: Double, downloaded: Int64, decoding: Bool = false) -> Bool {
        // Reading the MP4 index can take longer than decoding the first picture.
        // Start the decoder's own deadline only when VLC enters playing state.
        if decoding {
            let start = decodingSince ?? elapsed
            decodingSince = start
            return elapsed - start >= 15
        }
        decodingSince = nil
        if downloaded > lastBytes {
            lastBytes = downloaded
            lastProgress = elapsed
        }
        return elapsed >= 90 || elapsed - lastProgress >= RelayProbe.relayTimeout
    }
}

struct RelayProbe {
    static let relayTimeout: Double = 12
    enum Action { case wait, seek, ready, cannotSeek, unreachable }

    private let target: Double
    private let timeout: Double
    private var started = false
    private var seekTime: Double?
    private var framesAtTarget: Int32?

    init(target: Double, timeout: Double = RelayProbe.relayTimeout) {
        self.target = target
        self.timeout = timeout
    }

    mutating func sample(elapsed: Double, playing: Bool, seekable: Bool,
                         position: Double, frames: Int32) -> Action {
        guard elapsed < timeout else {
            return started && target > 0 ? .cannotSeek : .unreachable
        }
        guard playing else {
            framesAtTarget = nil
            return .wait
        }
        started = true
        guard target > 0 else { return frames > 0 ? .ready : .wait }
        guard let seekTime else {
            guard seekable else { return .wait }
            self.seekTime = elapsed
            return .seek
        }
        // Allow playback to advance while the decoder catches up after the seek.
        guard position >= max(0, target - 1.5), position <= target + (elapsed - seekTime) + 1.5 else {
            framesAtTarget = nil
            return .wait
        }
        // VLC can update the clock before replacing the frame from the old position.
        if let previous = framesAtTarget, frames > previous { return .ready }
        framesAtTarget = frames
        return .wait
    }
}
