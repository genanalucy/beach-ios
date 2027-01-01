import MobileVLCKit
import UIKit

/// Fallback for containers the native thumbnail generator cannot open.
/// This decoder has no audio output and never owns the playback surface.
@MainActor
final class VLCScrubReader {
    private let url: URL
    private let direct: Bool
    private let userAgent: String?
    private var decoder: PreviewDecoder?
    private static var draining: Task<Void, Never>?
    private var serial = 0

    init(url: URL, direct: Bool, userAgent: String? = nil) {
        self.url = url
        self.direct = direct
        self.userAgent = userAgent
    }

    func image(seconds: Double, duration: Double) async -> UIImage? {
        guard !Task.isCancelled, duration.isFinite, seconds.isFinite, duration > 0 else { return nil }
        let target = min(max(0, seconds), max(0, duration - 0.65))
        if decoder?.failed == true { stop() }
        serial &+= 1
        let ticket = serial
        // A new gesture can arrive while the previous player is still stopping.
        // Only the surviving request should open a network connection.
        await Self.draining?.value
        guard ticket == serial, !Task.isCancelled else { return nil }
        let session = decoder ?? PreviewDecoder()
        decoder = session
        var captured = false
        defer {
            if serial == ticket && !captured { stop() }
        }
        let before = await session.run { [url, direct, userAgent] session -> Int32? in
            let reuse = session.player != nil
            guard let player = session.player ?? session.open(url: url, direct: direct, userAgent: userAgent, at: target)
            else { return nil }
            let count = player.media?.statistics.displayedPictures ?? 0
            player.play()
            if reuse { player.time = VLCTime(int: Int32(min(target * 1000, Double(Int32.max)))) }
            return count
        }
        guard let before else { return nil }
        for _ in 0..<100 {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return nil }
            guard ticket == serial, !Task.isCancelled, !session.failed else { return nil }
            guard session.hasFrame(at: target) else { continue }
            let result = await session.run { session -> PreviewDecoder.Snapshot in
                guard let player = session.player, player.isPlaying,
                      (player.media?.statistics.displayedPictures ?? 0) > before else { return .waiting }
                let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
                defer { try? FileManager.default.removeItem(at: path) }
                guard BeachSaveSnapshot(player, path.path, 320),
                      let data = try? Data(contentsOf: path) else { return .failed }
                player.pause()
                return .image(data)
            }
            guard ticket == serial, !Task.isCancelled else { return nil }
            if case .waiting = result { continue }
            guard case .image(let data) = result, let image = UIImage(data: data) else { return nil }
            captured = true
            return image
        }
        return nil
    }

    func stop(completion: (@MainActor () -> Void)? = nil) {
        serial &+= 1
        defer { Self.whenStopped(completion) }
        guard let session = decoder else { return }
        decoder = nil
        let previous = Self.draining
        Self.draining = Task { @MainActor in
            await session.stop()
            session.player?.drawable = nil
            await session.run { $0.vlcSession = nil }
            session.surface = nil
            await previous?.value
        }
    }

    // A failed read or a prior stop may already have detached the decoder.
    static func whenStopped(_ completion: (@MainActor () -> Void)?) {
        guard let completion else { return }
        guard let draining else { completion(); return }
        Task { @MainActor in
            await draining.value
            completion()
        }
    }
}

// The reader owns the UIView on main. Only read VLCKit's main-queue cached
// time/state between completed jobs. Never retain the player across an await.
private final class PreviewDecoder: @unchecked Sendable {
    private static let work = DispatchQueue(label: "app.beach.preview.vlc", qos: .userInitiated)
    enum Snapshot { case waiting, failed, image(Data) }
    var surface: UIView?
    var vlcSession: BeachVLCPlayer?
    var player: VLCMediaPlayer? { vlcSession?.player }

    @MainActor init() {
        surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    }

    @MainActor var failed: Bool { player?.state == .error || player?.state == .ended }

    @MainActor func hasFrame(at target: Double) -> Bool {
        guard let player else { return false }
        return abs(Double(player.time.intValue) / 1000 - target) <= 0.85
    }

    @MainActor func run<T: Sendable>(_ action: @escaping @Sendable (PreviewDecoder) -> T) async -> T {
        await withCheckedContinuation { result in
            Self.work.async {
                result.resume(returning: action(self))
            }
        }
    }

    @MainActor func stop() async {
        // An in-flight open can still register observers and enqueue MediaChanged.
        guard await run({ $0.vlcSession != nil }) else { return }
        vlcSession?.prepareForStop()
        await withCheckedContinuation { stopped in
            PlaybackStops.closeVLC(on: Self.work, close: { self.vlcSession?.stopAndWait() },
                                   release: { stopped.resume() })
        }
    }

    func open(url: URL, direct: Bool, userAgent: String?, at seconds: Double) -> VLCMediaPlayer? {
        guard let session = BeachVLCPlayer() else { return nil }
        let player = session.player
        let media = VLCMedia(url: url)
        media.addOption(":no-audio")
        media.addOption(":no-spu")
        media.addOption(":network-caching=180")
        media.addOption(":start-time=\(seconds)")
        if direct {
            media.addOption(":http-user-agent=\(userAgent ?? RedirectTarget.playbackUserAgent)")
        }
        player.drawable = surface
        player.media = media
        vlcSession = session
        return player
    }
}
