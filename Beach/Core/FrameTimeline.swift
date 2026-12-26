import Foundation

/// Keep regular sample times unless the full movie would exceed the grid limit.
struct FrameTimeline: Equatable {
    static let enabledKey = "beach.play.fullTimeline"
    static let enabledByDefault = false
    static let intervalKey = "beach.play.fullTimelineIntervalSeconds"
    static let defaultInterval = 300
    static let intervals = [30] + (1...10).map { $0 * 60 }
    private static let maximumCount = 360

    static func validatedInterval(_ value: Int) -> Int {
        intervals.contains(value) ? value : defaultInterval
    }

    let duration: Double
    let count: Int
    private let step: Double

    init?(duration: Double, interval: Int = FrameTimeline.defaultInterval) {
        guard duration.isFinite, duration > 0, duration <= Double(Int32.max) / 1000 else { return nil }
        self.duration = duration
        let spacing = Double(Self.validatedInterval(interval))
        count = min(Self.maximumCount, max(1, Int(ceil(duration / spacing))))
        step = max(spacing, duration / Double(Self.maximumCount))
    }

    func seconds(at index: Int) -> Double {
        Double(max(0, min(count - 1, index))) * step
    }

    func index(at seconds: Double) -> Int {
        guard seconds.isFinite else { return 0 }
        return min(count - 1, Int((max(0, min(seconds, duration)) / step + 1e-9).rounded(.down)))
    }
}

/// Offscreen cells should never leave behind a backlog of network seeks.
struct FrameQueue {
    private(set) var visible = Set<Int>()
    private var pending: [Int] = []

    mutating func show(_ index: Int, cached: Bool) {
        visible.insert(index)
        if !cached && !pending.contains(index) { pending.append(index) }
    }

    mutating func hide(_ index: Int) {
        visible.remove(index)
        pending.removeAll { $0 == index }
    }

    mutating func next() -> Int? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }
}
