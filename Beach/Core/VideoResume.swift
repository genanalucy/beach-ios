import Foundation

/// Preserve the initial pause position across repeated VLC state notifications.
struct VideoResume {
    private var entry: (audio: Bool, playing: Bool, position: Double)?

    mutating func enter(audio: Bool, playing: Bool, position: Double) {
        if entry == nil { entry = (audio, playing, position) }
    }

    mutating func leave(position: Double, resume: Bool) -> (target: Double, play: Bool)? {
        guard let saved = entry else { return nil }
        entry = nil
        let useLive = saved.audio && position.isFinite && position >= 0
        return (useLive ? position : saved.position, !saved.audio && saved.playing && resume)
    }
}
