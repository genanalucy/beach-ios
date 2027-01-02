import BeachMPV
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A paused, offscreen decoder. Only the main player owns an audio session
/// and a video surface. Never wait on a native decoder from the UI thread.
@MainActor
final class MPVScrubReader {
    private let url: URL
    private let direct: Bool
    private let userAgent: String?
    private var client: MPVClient?
    private var state = MPVClient.State()
    private var serial = 0
    private static var draining: Task<Void, Never>?

    init(url: URL, direct: Bool, userAgent: String? = nil) {
        self.url = url
        self.direct = direct
        self.userAgent = userAgent
    }

    deinit { client?.shutdown() }

    private func options(at target: Double, keyframes: Bool) -> [String: String] {
        var options = [
            "config": "no", "idle": "yes", "keep-open": "yes", "pause": "yes",
            "start": String(target), "vo": "null", "ao": "null", "hwdec": "no",
            "aid": "no", "sid": "no", "sub-auto": "no", "audio-file-auto": "no",
            "autoload-files": "no", "tls-verify": "yes", "network-timeout": "4",
            "vd-lavc-threads": "2", "vd-lavc-fast": "yes", "vd-lavc-skiploopfilter": "nonkey",
            "vd-lavc-o": "max_pixels=9000000",
            "vf": "lavfi=[scale=384:216:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=fast_bilinear]",
            "cache": "no", "demuxer-readahead-secs": "0", "demuxer-max-bytes": "4MiB",
            "demuxer-max-back-bytes": "0",
        ]
        if ScrubPreviewPolicy.idleTimeout(for: url) == nil {
            options["cache"] = "yes"
            options["cache-secs"] = "1"
            options["demuxer-readahead-secs"] = "1"
            options["demuxer-max-bytes"] = "8MiB"
            options["demuxer-max-back-bytes"] = "4MiB"
        }
        if keyframes { options["hr-seek"] = "no" }
        if let ca = Bundle.main.path(forResource: "mpv-ca", ofType: "pem") { options["tls-ca-file"] = ca }
        if direct { options["user-agent"] = userAgent ?? RedirectTarget.playbackUserAgent }
        return options
    }

    #if canImport(UIKit)
    func image(seconds: Double, duration: Double, keyframes: Bool) async -> (UIImage, Double)? {
        guard let (frame, time) = await frame(seconds: seconds, duration: duration, keyframes: keyframes),
              let provider = CGDataProvider(data: frame.pixels as CFData) else { return nil }
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: frame.stride, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: flags), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return (UIImage(cgImage: image), time)
    }
    #endif

    func frame(seconds: Double, duration: Double, keyframes: Bool = false) async -> (MPVClient.Frame, Double)? {
        guard seconds.isFinite, duration.isFinite, duration > 0, !Task.isCancelled else { return nil }
        let target = min(max(0, seconds), max(0, duration - 0.1))
        serial &+= 1
        let ticket = serial
        // A fast succession of gestures must not open a new connection per cancellation.
        if client == nil { await Self.draining?.value }
        guard ticket == serial, !Task.isCancelled else { return nil }
        let before = state.frames
        let session: MPVClient
        let seekID: UInt64
        if let client {
            session = client
            seekID = UInt64(truncatingIfNeeded: ticket)
            session.seek(target, keyframes: keyframes, id: seekID)
        } else {
            seekID = 0
            session = MPVClient()
            client = session
            session.start(url: url, options: options(at: target, keyframes: keyframes), window: nil,
                          pollIntervalMS: 16) { [weak self, weak session] update in
                Task { @MainActor in
                    guard let self, let session, self.client === session else { return }
                    self.state = update
                }
            }
        }
        defer { if serial == ticket { session.idlePreview() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return nil }
            guard serial == ticket, !Task.isCancelled else { return nil }
            guard !state.failed, !state.ended else { stop(); return nil }
            // A superseded seek may publish its last picture after the next gesture starts.
            let actual = state.position
            guard state.ready, state.settledSeekID == seekID, state.frames != before,
                  keyframes || abs(actual - target) <= 0.15 else { continue }
            let snapshot = await session.snapshot()
            guard serial == ticket, !Task.isCancelled else { return nil }
            guard let sample = snapshot, sample.width <= 384, sample.height <= 216 else { stop(); return nil }
            return (sample, actual)
        }
        if serial == ticket && !Task.isCancelled { stop() }
        return nil
    }

    func stop(completion: (@MainActor () -> Void)? = nil) {
        serial &+= 1
        if let client {
            self.client = nil
            state = MPVClient.State()
            let previous = Self.draining
            Self.draining = Task {
                await withCheckedContinuation { done in client.shutdown { done.resume() } }
                await previous?.value
            }
        }
        Self.whenStopped(completion)
    }

    // A cancelled read or an earlier hide may already have detached the client.
    static func whenStopped(_ completion: (@MainActor () -> Void)?) {
        guard let completion else { return }
        guard let draining else { completion(); return }
        Task { @MainActor in
            await draining.value
            completion()
        }
    }
}
