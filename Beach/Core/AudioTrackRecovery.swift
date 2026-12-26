import Foundation

struct AudioTrackRecovery {
    private var previous: Int32?
    private var pending: (track: Int32, until: TimeInterval)?

    // VLC can report -1 before stream discovery finishes or while a seek settles.
    // Query the full list only when playback has no selected track.
    mutating func replacement(current: Int32, indexes: @autoclosure () -> [Any]?, uptime: TimeInterval) -> Int32? {
        if current >= 0 {
            previous = current
            pending = nil
            return nil
        }
        guard let indexes = indexes() else { return nil }
        let available = indexes.compactMap { ($0 as? NSNumber)?.int32Value }.filter { $0 >= 0 }
        guard let first = available.first else { return nil }
        let target = available.first { $0 == previous } ?? first
        // Selection is asynchronous. Give VLC time to acknowledge it before retrying.
        if let pending, pending.track == target, uptime < pending.until { return nil }
        pending = (target, uptime + 1)
        return target
    }
}
