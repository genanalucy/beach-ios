import SwiftUI
import UIKit

@MainActor
final class BeachOrientationDelegate: NSObject, UIApplicationDelegate {
    static weak var player: PlayerOrientation?

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        guard let player = Self.player, window == nil || player.window === window else {
            return .allButUpsideDown
        }
        return player.mask
    }
}

@MainActor
final class PlayerOrientation: ObservableObject {
    @Published private(set) var denied = false
    fileprivate private(set) var mask: UIInterfaceOrientationMask = .allButUpsideDown
    fileprivate private(set) weak var window: UIWindow?
    private var original: UIInterfaceOrientationMask?
    private var manualMask: UIInterfaceOrientationMask?
    private var rotation: Task<Void, Never>?

    fileprivate func appeared(in window: UIWindow, entry: String) {
        guard let scene = window.windowScene else { return }
        self.window = window
        if original == nil {
            switch scene.interfaceOrientation {
            case .landscapeLeft: original = .landscapeLeft
            case .landscapeRight: original = .landscapeRight
            default: original = .portrait
            }
            if let manualMask { mask = manualMask }
            else if entry == "portrait" { mask = .portrait }
            else if entry == "landscape" { mask = .landscape }
        }
        BeachOrientationDelegate.player = self
        recheck()
    }

    func toggle(landscape: Bool) {
        mask = landscape ? .portrait : .landscape
        manualMask = mask
        recheck()
    }

    func recheck() {
        rotation?.cancel()
        guard mask != .allButUpsideDown, let window, let scene = window.windowScene else { return }
        denied = false
        refresh(window)
        // A geometry request can be ignored during a presentation even without an error.
        // Verify the actual scene after UIKit has had time to finish each transition.
        rotation = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            for _ in 0..<3 {
                guard !Task.isCancelled, scene.activationState == .foregroundActive,
                      BeachOrientationDelegate.player === self else { return }
                if matches(scene) { return }
                refresh(window)
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in
                    // The next check handles transient refusals as well as silent failures.
                }
                do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
            }
            guard !Task.isCancelled, scene.activationState == .foregroundActive else { return }
            denied = !matches(scene)
        }
    }

    private func matches(_ scene: UIWindowScene) -> Bool {
        mask == .landscape ? scene.interfaceOrientation.isLandscape : scene.interfaceOrientation.isPortrait
    }

    fileprivate func restore() {
        rotation?.cancel()
        guard BeachOrientationDelegate.player === self else { return }
        let previous = mask == .allButUpsideDown ? nil : original
        BeachOrientationDelegate.player = nil
        mask = .allButUpsideDown
        original = nil
        guard let window else { return }
        refresh(window)
        self.window = nil
        guard let previous, let scene = window.windowScene else { return }
        Task { @MainActor in
            await Task.yield()
            guard BeachOrientationDelegate.player == nil, scene.activationState == .foregroundActive else { return }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: previous))
        }
    }

    private func refresh(_ window: UIWindow) {
        var controller = window.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
    }
}

private struct PlayerWindow: UIViewControllerRepresentable {
    let orientation: PlayerOrientation
    let entry: String

    final class Controller: UIViewController {
        var orientation: PlayerOrientation?
        var entry = "landscape"

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let window = view.window { orientation?.appeared(in: window, entry: entry) }
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.orientation = orientation
        controller.entry = entry
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.orientation?.restore()
    }
}

extension View {
    func playerOrientation(_ orientation: PlayerOrientation, entry: String, enabled: Bool = true) -> some View {
        background {
            if enabled {
                PlayerWindow(orientation: orientation, entry: entry).allowsHitTesting(false)
            }
        }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
                if enabled { orientation.recheck() }
            }
    }
}
