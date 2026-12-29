import Foundation

/// Count time only between advancing playback samples. A seek starts a new interval.
struct WatchMeter {
    private static let minimumWatchTime: Double = 5
    private var qualified = false
    private var lastSavedPosition: Double?
    private var previous: (time: Double, position: Double, rate: Double)?
    private(set) var seconds: Double = 0
    private var hours: [Date: Double] = [:]
    private(set) var seeks = 0

    mutating func sample(position: Double, rate: Double, uptime: Double, now: Date = Date()) {
        guard position.isFinite, uptime.isFinite, rate.isFinite, rate >= 0 else {
            interrupt()
            return
        }
        // A rate change closes the old interval. Zero closes it without starting another.
        defer { previous = rate > 0 ? (uptime, position, rate) : nil }
        guard let old = previous else { return }
        let wall = uptime - old.time
        let elapsed = (position - old.position) / old.rate
        guard wall > 0, elapsed > 0, elapsed <= wall + 0.8 else { return }
        let watched = min(wall, elapsed + 0.08)
        seconds += watched
        // Attribute time before draining so pauses and midnight do not move it.
        let calendar = Calendar.current
        var cursor = now.addingTimeInterval(-watched)
        while cursor < now, let hour = calendar.dateInterval(of: .hour, for: cursor), hour.end > cursor {
            let end = min(now, hour.end)
            hours[hour.start, default: 0] += end.timeIntervalSince(cursor)
            cursor = end
        }
    }

    mutating func interrupt(seek: Bool = false) {
        previous = nil
        if seek { seeks += 1 }
    }

    // MPV may notify pause synchronously, then the view saves again on exit.
    mutating func drain(at position: Double) -> (Double, Int, [Date: Double])? {
        guard position != lastSavedPosition || seconds > 0 || seeks > 0 else { return nil }
        guard let sample = drain() else { return nil }
        lastSavedPosition = position
        return sample
    }

    // Pausing or seeking before the first report must not discard time already watched.
    mutating func drain() -> (Double, Int, [Date: Double])? {
        guard qualified || seconds >= Self.minimumWatchTime else { return nil }
        qualified = true
        defer { seconds = 0; seeks = 0; hours.removeAll(keepingCapacity: true) }
        return (seconds, seeks, hours)
    }
}
