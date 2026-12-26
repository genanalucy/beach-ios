import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

enum PlayerPan {
    case began(horizontal: Bool, brightness: Bool)
    case changed(x: CGFloat, y: CGFloat)
    case ended(cancelled: Bool)
}

struct PlayerGestures: UIViewRepresentable {
    let onTap: (CGFloat) -> Void
    let onDoubleTap: (CGFloat) -> Void
    let onHold: (Bool, CGFloat) -> Void
    let onPan: (PlayerPan) -> Void
    let onZoom: (CGFloat, Bool) -> Void
    let onMove: (CGSize, Bool) -> Void
    let onReset: () -> Void
    var floating = false
    var preferences = GesturePreferences()

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let surface = UIView()
        surface.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        tap.require(toFail: double)
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 12
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.pinch(_:)))
        let move = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.move(_:)))
        move.minimumNumberOfTouches = 2
        move.maximumNumberOfTouches = 2
        let reset = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.reset))
        reset.numberOfTouchesRequired = 2
        coordinator.pinchGesture = pinch
        coordinator.moveGesture = move
        coordinator.resetGesture = reset
        let gestures: [UIGestureRecognizer] = [tap, double, hold, pan, pinch, move, reset]
        for gesture in gestures {
            gesture.delegate = coordinator
            surface.addGestureRecognizer(gesture)
        }
        coordinator.applyPreferences()
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.cancel),
            name: UIApplication.willResignActiveNotification, object: nil)
        return surface
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.owner = self
        context.coordinator.applyPreferences()
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.cancel()
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var owner: PlayerGestures
        weak var pinchGesture: UIPinchGestureRecognizer?
        weak var moveGesture: UIPanGestureRecognizer?
        weak var resetGesture: UITapGestureRecognizer?
        private enum Active { case hold, pan }
        private var active: Active?
        private var zooming = false
        private var moving = false
        private var holdX: CGFloat = 0.5
        private var tapX: CGFloat = 0.5
        private var doubleX: CGFloat = 0.5
        init(_ owner: PlayerGestures) { self.owner = owner }

        func applyPreferences() {
            let settings = owner.preferences
            let fullScreen = !owner.floating
            pinchGesture?.isEnabled = fullScreen && settings.pinch
            moveGesture?.isEnabled = fullScreen && settings.move
            resetGesture?.isEnabled = fullScreen && settings.reset
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view = gesture.view, view.bounds.width > 0 else { return false }
            let x = min(1, max(0, touch.location(in: view).x / view.bounds.width))
            if gesture is UILongPressGestureRecognizer && gesture.numberOfTouches == 0 {
                holdX = x
            } else if let tap = gesture as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 1 {
                if tap.numberOfTapsRequired == 1 { tapX = x }
                else if touch.tapCount % 2 != 0 { doubleX = x }
            }
            return true
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            (gesture === pinchGesture && other === moveGesture) ||
            (gesture === moveGesture && other === pinchGesture)
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) { owner.onTap(tapX) }
        @objc func doubleTap(_ gesture: UITapGestureRecognizer) { owner.onDoubleTap(doubleX) }
        @objc func reset() { owner.onReset() }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                active = .hold
                owner.onHold(true, holdX)
            case .ended, .cancelled, .failed:
                if active == .hold { cancel() }
            default: break
            }
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else {
                if active == .pan { cancel() }
                return
            }
            let translation = gesture.translation(in: view.window)
            if gesture.state == .began {
                let start = gesture.location(in: view).x - translation.x
                let axis = max(abs(translation.x), abs(translation.y)) >= 1
                    ? translation : gesture.velocity(in: view)
                let horizontal = abs(axis.x) >= abs(axis.y)
                active = .pan
                if owner.floating {
                    let route = FloatingPan(start: start / view.bounds.width, horizontal: horizontal)
                    owner.onPan(.began(horizontal: route == .seek, brightness: route == .brightness))
                } else {
                    owner.onPan(.began(horizontal: horizontal, brightness: start < view.bounds.midX))
                }
            }
            guard active == .pan else { return }
            switch gesture.state {
            case .began, .changed, .ended:
                owner.onPan(.changed(x: translation.x / view.bounds.width,
                                     y: translation.y / view.bounds.height))
                if gesture.state == .ended {
                    active = nil
                    owner.onPan(.ended(cancelled: false))
                }
            case .cancelled, .failed: cancel()
            default: break
            }
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                zooming = true
                gesture.scale = 1
                owner.onZoom(1, false)
            case .changed, .ended:
                guard zooming else { return }
                let finished = gesture.state == .ended
                if finished { zooming = false }
                owner.onZoom(gesture.scale, finished)
            case .failed, .cancelled:
                if zooming {
                    zooming = false
                    owner.onZoom(1, true)
                }
            default: break
            }
        }

        @objc func move(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                moving = true
                gesture.setTranslation(.zero, in: gesture.view)
                owner.onMove(.zero, false)
            case .changed, .ended:
                guard moving else { return }
                let offset = gesture.translation(in: gesture.view)
                let finished = gesture.state == .ended
                if finished { moving = false }
                owner.onMove(CGSize(width: offset.x, height: offset.y), finished)
            case .failed, .cancelled:
                if moving {
                    moving = false
                    owner.onMove(.zero, true)
                }
            default: break
            }
        }

        @objc func cancel() {
            let previous = active
            active = nil
            switch previous {
            case .hold: owner.onHold(false, holdX)
            case .pan: owner.onPan(.ended(cancelled: true))
            case nil: break
            }
            if zooming { owner.onZoom(1, true); zooming = false }
            if moving { owner.onMove(.zero, true); moving = false }
        }
    }
}

@MainActor final class PlayerLevels: ObservableObject {
    fileprivate weak var systemVolume: MPVolumeView?
    private weak var adjustedScreen: UIScreen?
    private var initialBrightness: CGFloat?

    var volume: CGFloat {
        get { CGFloat(AVAudioSession.sharedInstance().outputVolume) }
        set {
            guard let slider = systemVolume?.subviews.compactMap({ $0 as? UISlider }).first,
                  slider.isEnabled else { return }
            slider.setValue(Float(min(1, max(0, newValue))), animated: false)
            slider.sendActions(for: .valueChanged)
        }
    }

    var brightness: CGFloat {
        get { screen.brightness }
        set {
            let screen = self.screen
            if initialBrightness == nil {
                adjustedScreen = screen
                initialBrightness = screen.brightness
            }
            screen.brightness = min(1, max(0.01, newValue))
        }
    }

    private var screen: UIScreen { systemVolume?.window?.windowScene?.screen ?? UIScreen.main }

    func restoreBrightness() {
        if let initialBrightness { adjustedScreen?.brightness = initialBrightness }
        initialBrightness = nil
        adjustedScreen = nil
    }
}

struct SystemVolumeControl: UIViewRepresentable {
    let levels: PlayerLevels

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.clipsToBounds = true
        levels.systemVolume = view
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        levels.systemVolume = view
    }
}
