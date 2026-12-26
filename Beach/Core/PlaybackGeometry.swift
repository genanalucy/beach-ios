import Foundation

enum PlaybackGeometry {
    // Ratio between centered aspect-fit and aspect-fill, independent of rotation.
    static func fillScale(video: CGSize, screen: CGSize) -> CGFloat {
        guard video.width > 0, video.height > 0, screen.width > 0, screen.height > 0 else { return 1 }
        let ratio = (screen.width / screen.height) / (video.width / video.height)
        return max(ratio, 1 / ratio)
    }

    static func zoom(_ value: CGFloat, fill: CGFloat, snap: Bool) -> CGFloat {
        if snap && abs(value - 1) < 0.055 { return 1 }
        if snap && abs(value - fill) < fill * 0.045 { return fill }
        return min(max(3, fill), max(1, value))
    }

    static let swipeSensitivityRange = 0.5...20.0
    static let defaultSwipeSensitivity = 1.5

    // Only relative swipes use the multiplier. The timeline maps to the whole film.
    static func scrub(from start: Double, by fraction: CGFloat, duration: Double,
                      sensitivity: Double = defaultSwipeSensitivity) -> Double {
        let span = min(duration, max(45, min(240, duration * 0.08)))
        let gain = min(swipeSensitivityRange.upperBound, max(swipeSensitivityRange.lowerBound, sensitivity))
        return min(duration, max(0, start + Double(fraction) * span * gain))
    }

    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let t = Int(min(31_536_000, max(0, seconds)))
        let hours = t >= 3600 ? "\(t / 3600):" : ""
        return hours + String(format: "%02d:%02d", t / 60 % 60, t % 60)
    }
}

struct TimelineDrag {
    private(set) var fraction: CGFloat
    private var lastX: CGFloat

    init(start: CGFloat, current: CGFloat, width: CGFloat) {
        lastX = start
        let touch = start / max(1, width)
        fraction = min(1, max(0, abs(start - current * width) <= 20 ? current : touch))
    }

    mutating func update(x: CGFloat, vertical: CGFloat, width: CGFloat) {
        // Integrate deltas so moving away from the track never moves the playhead on its own.
        let gain: CGFloat = abs(vertical) > 105 ? 0.1 : abs(vertical) > 48 ? 0.35 : 1
        fraction = min(1, max(0, fraction + (x - lastX) / max(1, width) * gain))
        lastX = x
    }
}
