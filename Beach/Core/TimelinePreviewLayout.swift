import Foundation

struct TimelinePreviewLayout {
    let width: CGFloat
    let offsetX: CGFloat

    // The card can extend over the time labels, but must stay inside the row.
    init(rowWidth: CGFloat, trackStart: CGFloat, thumbX: CGFloat) {
        width = min(180, max(0, rowWidth))
        let left = trackStart + thumbX - width / 2
        offsetX = max(0, min(rowWidth - width, left)) - trackStart
    }
}
