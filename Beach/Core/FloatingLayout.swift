import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum PlayerMode {
    case fullScreen, floating, stowed
}

enum FloatingPan {
    case seek, volume, brightness

    init(start: CGFloat, horizontal: Bool) {
        if horizontal { self = .seek }
        else { self = start < 0.5 ? .volume : .brightness }
    }
}

// Store location relative to the browsing area so it survives rotation and resizing.
struct FloatingPosition {
    private var anchor = CGPoint(x: 1, y: 1)

    func frame(in layout: FloatingLayout, tier: FloatingSize?, drag: CGSize? = nil) -> CGRect {
        let bounds = layout.bounds
        let center = CGPoint(x: bounds.minX + bounds.width * anchor.x, y: bounds.minY + bounds.height * anchor.y)
        let base = layout.frame(for: tier, center: center, snap: true)
        guard let drag else { return base }
        return layout.frame(for: tier, center: CGPoint(x: base.midX + drag.width, y: base.midY + drag.height), snap: false)
    }

    mutating func move(by drag: CGSize, in layout: FloatingLayout, tier: FloatingSize?) {
        let target = frame(in: layout, tier: tier, drag: drag)
        let bounds = layout.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        anchor = CGPoint(x: (target.midX - bounds.minX) / bounds.width,
                         y: (target.midY - bounds.minY) / bounds.height)
    }
}

enum FloatingSize: CaseIterable, Equatable {
    case small, medium, large

    var next: Self {
        switch self {
        case .small: .medium
        case .medium: .large
        case .large: .small
        }
    }

    fileprivate var widthFraction: CGFloat {
        switch self {
        case .small: 0.614
        case .medium: 0.76
        case .large: 0.96
        }
    }
}

struct FloatingLayout {
    let bounds: CGRect

    private var area: CGRect {
        guard bounds.width >= 16, bounds.height >= 16 else {
            return CGRect(x: bounds.midX, y: bounds.midY, width: 0, height: 0)
        }
        return bounds.insetBy(dx: 8, dy: 8)
    }

    func size(for tier: FloatingSize) -> CGSize {
        // Scale all three sizes together when landscape height limits the largest window.
        let area = self.area
        let widthLimit = area.height * 16 / 9 / FloatingSize.large.widthFraction
        let width = min(area.width, min(bounds.width, widthLimit) * tier.widthFraction)
        return CGSize(width: width, height: min(area.height, width * 9 / 16))
    }

    func frame(for tier: FloatingSize?, center: CGPoint?, snap: Bool) -> CGRect {
        let area = self.area
        let size = tier.map { self.size(for: $0) }
            ?? CGSize(width: min(96, area.width), height: min(44, area.height))
        let center = center ?? CGPoint(x: area.maxX, y: area.maxY)
        let right = area.maxX - size.width
        let x: CGFloat
        if snap && tier != .large {
            x = center.x < area.midX ? area.minX : right
        } else {
            x = max(area.minX, min(right, center.x - size.width / 2))
        }
        let y = max(area.minY, min(area.maxY - size.height, center.y - size.height / 2))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}
