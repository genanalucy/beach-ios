import Foundation

/// Media input bytes reported by VLC for one open attempt.
struct PlaybackTraffic {
    private var previous: Int32?
    private(set) var total: Int64 = 0
    private var window: [(time: Double, bytes: Int64)] = []
    private(set) var rateText: String?

    var hasData: Bool { total > 0 }
    var receivedText: String? { previous == nil ? nil : Self.size(Double(total)) }

    mutating func reset() { self = PlaybackTraffic() }

    mutating func sample(bytes: Int32?, uptime: Double) {
        guard let bytes, uptime.isFinite else {
            window.removeAll(keepingCapacity: true)
            rateText = nil
            return
        }

        // libvlc 3 exposes a signed 32-bit counter. Subtract before widening
        // so a wrap through Int32.min or zero produces a small positive delta.
        if let previous {
            let delta = bytes &- previous
            if delta >= 0 {
                total += Int64(delta)
            } else {
                // VLC restarted its input, for example after a seek.
                total += Int64(UInt32(bitPattern: bytes))
                window.removeAll(keepingCapacity: true)
            }
        } else {
            total = Int64(UInt32(bitPattern: bytes))
        }
        previous = bytes

        if let last = window.last, uptime < last.time || uptime - last.time > 3 {
            window.removeAll(keepingCapacity: true)
        }
        if let last = window.last, uptime - last.time < 0.2 { return }
        window.append((uptime, total))
        while window.count > 2 && window[1].time <= uptime - 1 { window.removeFirst() }
        guard let first = window.first, uptime > first.time else {
            rateText = nil
            return
        }
        let rate = Double(total - first.bytes) / (uptime - first.time)
        rateText = Self.size(rate) + "/s"
    }

    private static func size(_ value: Double) -> String {
        switch value {
        case 1_000_000_000...: return String(format: "%.2f GB", value / 1_000_000_000)
        case 1_000_000...: return String(format: "%.1f MB", value / 1_000_000)
        case 1..<1_000: return String(format: "%.0f B", value)
        default: return String(format: "%.0f KB", value / 1_000)
        }
    }
}
