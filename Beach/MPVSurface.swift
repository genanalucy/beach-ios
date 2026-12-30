import Metal
import UIKit

/// MoltenVK configures the drawable on its own thread. Keep the layer it
/// controls separate from the root layer whose delegate is a UIKit view.
final class MPVSurface: UIView {
    private let metal = CAMetalLayer()
    private var pending: ((CAMetalLayer) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(metal)
    }

    required init?(coder: NSCoder) { nil }

    override var frame: CGRect {
        didSet {
            if frame.size != oldValue.size || frame.origin != oldValue.origin { updateDrawable() }
        }
    }

    override var bounds: CGRect {
        didSet {
            if bounds.size != oldValue.size { updateDrawable() }
        }
    }

    func whenReady(_ start: @escaping (CAMetalLayer) -> Void) {
        pending = start
        updateDrawable()
    }

    func cancelStart() {
        pending = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDrawable()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawable()
    }

    func updateDrawable() {
        let scale = window?.screen.scale ?? (traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale)
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard bounds.width > 1, bounds.height > 1, size.width.isFinite, size.height.isFinite,
              size.width > 1, size.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.frame = bounds
        metal.contentsScale = scale
        if metal.drawableSize != size { metal.drawableSize = size }
        CATransaction.commit()
        if window != nil {
            let start = pending
            pending = nil
            start?(metal)
        }
    }
}
