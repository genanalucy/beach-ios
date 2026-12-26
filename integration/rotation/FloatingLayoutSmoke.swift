import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main
struct FloatingLayoutSmoke {
    static func main() {
        precondition(FloatingSize.small.next == .medium)
        precondition(FloatingSize.medium.next == .large)
        precondition(FloatingSize.large.next == .small)

        let phone = FloatingLayout(bounds: CGRect(x: 0, y: 60, width: 430, height: 736))
        checkPan()
        checkPosition(in: phone)
        let widths: [CGFloat] = [0.614, 0.76, 0.96]
        for (tier, fraction) in zip(FloatingSize.allCases, widths) {
            precondition(abs(phone.size(for: tier).width - 430 * fraction) < 0.01)
        }
        let tray = phone.frame(for: nil, center: nil, snap: true)
        precondition(tray == CGRect(x: 326, y: 744, width: 96, height: 44))
        let left = CGPoint(x: 204, y: 360)
        let right = CGPoint(x: 226, y: 360)
        for tier: FloatingSize? in [.small, .medium, nil] {
            let dragging = phone.frame(for: tier, center: left, snap: false)
            precondition(dragging.midX == left.x && dragging.midY == left.y)
            precondition(phone.frame(for: tier, center: left, snap: true).minX == 8)
            precondition(phone.frame(for: tier, center: right, snap: true).maxX == 422)
        }
        let center = CGPoint(x: 215, y: 450)
        let free = phone.frame(for: .large, center: center, snap: true)
        precondition(free.midX == center.x && free.midY == center.y)

        for bounds in [CGRect(x: 0, y: 20, width: 320, height: 451),
                       CGRect(x: 59, y: 0, width: 734, height: 253),
                       CGRect(x: 47, y: 0, width: 750, height: 294)] {
            let layout = FloatingLayout(bounds: bounds)
            let area = bounds.insetBy(dx: 8, dy: 8)
            var lastWidth: CGFloat = 0
            for tier in FloatingSize.allCases {
                let size = layout.size(for: tier)
                precondition(abs(size.width / size.height - 16.0 / 9.0) < 0.001)
                precondition(size.width > lastWidth)
                lastWidth = size.width
                let rotated = layout.frame(for: tier, center: center, snap: true)
                precondition(area.contains(rotated))
                for point in [CGPoint.zero, CGPoint(x: 1200, y: 1200)] {
                    let frame = layout.frame(for: tier, center: point, snap: false)
                    precondition(area.contains(frame))
                }
            }
        }
        let empty = FloatingLayout(bounds: .zero)
        precondition(empty.frame(for: .large, center: nil, snap: false) == .zero)
        print("PASS floating layout")
    }

    private static func checkPan() {
        for start: CGFloat in [0, 0.1, 0.3, 0.499, 0.5, 0.7, 0.9, 1] {
            precondition(FloatingPan(start: start, horizontal: true) == .seek)
            precondition(FloatingPan(start: start, horizontal: false) == (start < 0.5 ? .volume : .brightness))
        }
    }

    private static func checkPosition(in phone: FloatingLayout) {
        let landscape = FloatingLayout(bounds: CGRect(x: 59, y: 0, width: 734, height: 294))
        for tier: FloatingSize? in [.small, .medium, nil] {
            var position = FloatingPosition()
            let start = position.frame(in: phone, tier: tier)
            let drag = CGSize(width: phone.bounds.midX - 10 - start.midX,
                              height: phone.bounds.midY - 20 - start.midY)
            let moving = position.frame(in: phone, tier: tier, drag: drag)
            precondition(moving.minX > 8 && moving.midX < phone.bounds.midX)
            precondition(position.frame(in: phone, tier: tier) == start)
            position.move(by: drag, in: phone, tier: tier)
            let docked = position.frame(in: phone, tier: tier)
            precondition(docked.minX == 8 && abs(docked.midY - moving.midY) < 0.01)
            let rotated = position.frame(in: landscape, tier: tier)
            let relativeY = (docked.midY - phone.bounds.minY) / phone.bounds.height
            precondition(rotated.minX == landscape.bounds.minX + 8)
            precondition(abs(rotated.midY - relativeY * landscape.bounds.height) < 0.01)
            precondition(position.frame(in: phone, tier: tier) == docked)
            position.move(by: CGSize(width: 240, height: -30), in: phone, tier: tier)
            precondition(position.frame(in: phone, tier: tier).maxX == phone.bounds.maxX - 8)
        }

        var free = FloatingPosition()
        let diagonal = CGSize(width: -104, height: -23)
        let moving = free.frame(in: landscape, tier: .large, drag: diagonal)
        free.move(by: diagonal, in: landscape, tier: .large)
        let released = free.frame(in: landscape, tier: .large)
        precondition(abs(released.midX - moving.midX) < 0.01)
        precondition(abs(released.maxX - (landscape.bounds.maxX - 8 - 104)) < 0.01)
        let portrait = free.frame(in: phone, tier: .large)
        free.move(by: CGSize(width: 0, height: -97), in: phone, tier: .large)
        let shifted = free.frame(in: phone, tier: .large)
        precondition(abs(shifted.midY - (portrait.midY - 97)) < 0.01)
        _ = free.frame(in: phone, tier: .small)
        precondition(free.frame(in: phone, tier: .large) == shifted)
    }
}
