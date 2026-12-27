import SwiftUI
import UIKit

@main
struct RotationSmoke: App {
    @UIApplicationDelegateAdaptor(BeachOrientationDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup { SmokeLibrary() }
    }
}

@MainActor
private enum Check {
    static let output = URL.documentsDirectory.appendingPathComponent("rotation.txt")
    static var log = ""
    static var dockHeights: [CGFloat] = []

    static func record(_ message: String) {
        log += message + "\n"
        try? log.write(to: output, atomically: true, encoding: .utf8)
    }

    static func checkMPVSurface() -> Bool {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else { return false }
        let surface = MPVSurface(frame: window.bounds)
        defer { surface.removeFromSuperview() }
        var count = 0
        var output: CAMetalLayer?
        surface.whenReady { layer in
            count += 1
            output = layer
        }
        surface.layoutIfNeeded()
        guard count == 0 else { return false }
        surface.frame = .zero
        window.addSubview(surface)
        guard count == 0 else { return false }
        surface.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        guard let output, count == 1, output.superlayer === surface.layer,
              output.delegate == nil, output.drawableSize.width == 160 * window.screen.scale else { return false }
        surface.frame = CGRect(x: 0, y: 0, width: 90, height: 160)
        surface.updateDrawable()
        guard count == 1, output.drawableSize.height == 160 * window.screen.scale else { return false }
        surface.removeFromSuperview()
        surface.whenReady { _ in count += 1 }
        surface.cancelStart()
        window.addSubview(surface)
        return count == 1
    }

    static func wait(_ step: String, landscape: Bool) async -> Bool {
        var streak = 0
        var last = "no active scene"
        record("Checking \(step)")
        for _ in 0..<100 {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                  let size = scene.keyWindow?.bounds.size else {
                streak = 0
                continue
            }
            let direction = scene.interfaceOrientation
            last = "orientation=\(direction.rawValue) window=\(size)"
            let matches = landscape ? direction.isLandscape && size.width > size.height
                                    : direction == .portrait && size.height > size.width
            streak = matches ? streak + 1 : 0
            if streak == 8 {
                record("OK \(step) \(last)")
                return true
            }
        }
        record("FAIL \(step) \(last)")
        return false
    }
}

private struct SmokeLibrary: View {
    @State private var started = false
    @State private var playing = false
    @State private var testingFilters = false

    var body: some View {
        Color.white.ignoresSafeArea()
            .overlay { if testingFilters { FilterSmoke() } }
            .overlay {
                if playing { SmokePlayer(playing: $playing) }
            }
            .onChange(of: playing) { _, active in
                guard !active else { return }
                Task { @MainActor in
                    if await Check.wait("restore portrait", landscape: false) {
                        testingFilters = true
                    }
                }
            }
            .task {
                guard !started else { return }
                started = true
                guard await Check.wait("initial portrait", landscape: false) else { return }
                guard Check.checkMPVSurface() else {
                    Check.record("FAIL MPV surface startup and cancellation")
                    return
                }
                Check.record("OK MPV surface startup, resize and cancellation")
                playing = true
            }
    }
}

private struct FilterSmoke: View {
    @State private var motion = DiscoverDockMotion()
    @State private var filters = DiscoverFilters()
    @State private var frame = CGRect.zero
    @State private var facets = DiscoverFacets(
        total: 39, tags: (1...20).map { .init(name: "Tag \($0)", count: 21 - $0) },
        years: [], quick: ["playable", "solo", "subtitle"])

    var body: some View {
        GeometryReader { proxy in
            ScrollView { Color.white.frame(height: 1200) }
                .id(String(describing: filters))
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    DiscoverDock(filters: $filters, motion: motion, facets: facets, lockedTag: false,
                                 height: proxy.size.height, failure: nil, retry: {}, advanced: {})
                        .background {
                            GeometryReader { panel in
                                Color.clear.onChange(of: panel.frame(in: .global), initial: true) { _, next in
                                    frame = next
                                    Check.dockHeights.append(next.height)
                                }
                            }
                        }
                }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            let closedHeight = frame.height
            motion.settle(to: true, reduceMotion: false)
            try? await Task.sleep(for: .milliseconds(700))
            let open = frame
            guard closedHeight > 0, open.height > closedHeight + 80 else {
                Check.record("FAIL panel did not expand, collapsed=\(closedHeight) expanded=\(open)")
                return
            }
            let travel = open.height - closedHeight
            for fraction: CGFloat in [0.6, 1] {
                guard await release(from: open.height, by: travel * fraction, to: closedHeight, travel: travel),
                      await release(from: closedHeight, by: -travel * fraction, to: open.height, travel: travel)
                else { return }
            }
            guard await release(from: open.height, by: travel * 0.4, to: open.height,
                                travel: travel, cancel: true) else { return }
            let original = facets
            filters.toggleTag("Tag 2", lockedTag: false)
            guard await stable("select tag", open) else { return }
            facets = DiscoverFacets(total: 4, tags: [.init(name: "Tag 7", count: 2)], years: [], quick: ["solo"])
            guard await stable("reload facets", open) else { return }
            filters.toggleTag("Tag 2", lockedTag: false)
            facets = original
            guard await stable("remove tag", open) else { return }
            filters.sort = "release"
            guard await stable("sort by release date", open) else { return }
            filters.ascending = true
            guard await stable("reverse release order", open) else { return }
            Check.record("Checking video loopback HTTP ranges")
            do {
                try await LoopbackSmoke.run()
                Check.record("OK loopback HEAD, cross-block, suffix, open-ended, 416, 404")
            } catch {
                Check.record("FAIL video loopback \(error)")
                return
            }
            Check.record("Checking scrub thumbnails through video loopback")
            do {
                let samples = try await FrameSmoke.run()
                Check.record("OK scrub frame luminance \(samples), live drag, held preview, timeline pixels and cancellation")
            } catch {
                Check.record("FAIL scrub frames \(error)")
                return
            }
            do {
                let folder = FeedbackArchive.mediaDirectory
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let item = folder.appendingPathComponent("private-name.png")
                defer { try? FileManager.default.removeItem(at: item) }
                let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
                    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                }
                try image.write(to: item)
                _ = try await FeedbackArchive.make(report: "Basic feedback", media: [])
                _ = try await FeedbackArchive.make(report: "Full feedback", media: [item])
                Check.record("OK created basic and full feedback archives")
            } catch {
                Check.record("FAIL feedback archives \(error)")
                return
            }
            Check.record("PASS")
        }
    }

    private func release(from start: CGFloat, by delta: CGFloat, to target: CGFloat,
                         travel: CGFloat, cancel: Bool = false) async -> Bool {
        motion.drag(by: CGSize(width: 0, height: delta), travel: travel)
        try? await Task.sleep(for: .milliseconds(180))
        let released = frame.height
        guard abs(released - (start - delta)) < 1 else {
            Check.record("FAIL tracking drag expected=\(start - delta) actual=\(released)")
            return false
        }
        Check.dockHeights = [released]
        motion.end(predicted: cancel ? nil : delta, reduceMotion: false)
        try? await Task.sleep(for: .milliseconds(500))
        let samples = Check.dockHeights
        let path = zip(samples, samples.dropFirst()).reduce(CGFloat.zero) { $0 + abs($1.1 - $1.0) }
        guard abs(frame.height - target) < 1, path <= abs(target - released) + 2 else {
            Check.record("FAIL release replay target=\(target) heights=\(samples)")
            return false
        }
        Check.record("OK release \(released) -> \(target), distance=\(path), samples=\(samples.count)")
        return true
    }

    private func stable(_ step: String, _ open: CGRect) async -> Bool {
        for _ in 0..<6 {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return false }
            guard motion.expanded, abs(frame.minY - open.minY) < 1, abs(frame.height - open.height) < 1 else {
                Check.record("FAIL \(step) expected=\(open) actual=\(frame) expanded=\(motion.expanded)")
                return false
            }
        }
        Check.record("OK \(step) dock=\(frame)")
        return true
    }
}

private struct SmokePlayer: View {
    @Binding var playing: Bool
    @StateObject private var orientation = PlayerOrientation()
    @State private var fullScreen = true

    var body: some View {
        Color.black.ignoresSafeArea()
            .playerOrientation(orientation, entry: "landscape", enabled: fullScreen)
            .task {
                guard await Check.wait("automatic landscape", landscape: true) else { return }
                fullScreen = false
                guard await Check.wait("browse while floating", landscape: false) else { return }
                fullScreen = true
                guard await Check.wait("expand to landscape", landscape: true) else { return }
                orientation.toggle(landscape: true)
                guard await Check.wait("manual portrait", landscape: false) else { return }
                fullScreen = false
                guard await Check.wait("float from portrait", landscape: false) else { return }
                fullScreen = true
                guard await Check.wait("preserve manual portrait", landscape: false) else { return }
                orientation.toggle(landscape: false)
                guard await Check.wait("manual landscape", landscape: true) else { return }
                playing = false
            }
    }
}
