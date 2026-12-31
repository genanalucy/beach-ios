import MobileVLCKit
import UIKit

enum PlaybackKernel: String, CaseIterable {
    case mpv = "MPV"
    case vlc = "VLC"
    static let key = "beach.play.kernel"
    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .mpv
    }
}

/// A single playback session keeps its engine even if settings change mid-film.
@MainActor
final class PlaybackEngine: NSObject, ObservableObject {
    let kernel: PlaybackKernel
    let vlc: VLCMediaPlayer?
    @Published private(set) var mpv: MPVPlayback?
    private var originalVolume: Int32 = 100
    private var pendingStops = 0
    private var stopWaiters: [() -> Void] = []

    init(kernel: PlaybackKernel = .current) {
        self.kernel = kernel
        vlc = kernel == .vlc ? VLCMediaPlayer() : nil
        super.init()
    }

    var isPlaying: Bool { mpv?.playing ?? vlc?.isPlaying ?? false }
    var isSeekable: Bool { mpv?.seekable ?? vlc?.isSeekable ?? false }
    var position: Double { mpv?.position ?? Double(vlc?.time.intValue ?? 0) / 1000 }
    var duration: Double { mpv?.duration ?? Double(vlc?.media?.length.intValue ?? 0) / 1000 }
    var displayed: Int32 { mpv?.displayed ?? vlc?.media?.statistics.displayedPictures ?? 0 }
    var videoSize: CGSize { mpv?.videoSize ?? vlc?.videoSize ?? .zero }
    var failed: Bool { mpv?.failed ?? (vlc?.state == .error) }
    var ended: Bool { mpv?.ended ?? (vlc?.state == .ended) }
    var rate: Float {
        get { mpv?.rate ?? vlc?.rate ?? 1 }
        set { mpv?.rate = newValue; vlc?.rate = newValue }
    }

    func open(_ url: URL, direct: Bool, cacheMS: Int, muted: Bool, userAgent: String? = nil) {
        if let vlc {
            let media = VLCMedia(url: url)
            PlaybackDecoder.configure(media, cacheMS: cacheMS)
            if direct {
                let agent = userAgent ?? RedirectTarget.playbackUserAgent
                vlc.libraryInstance.setHumanReadableName("Beach", withHTTPUserAgent: agent)
                media.addOption(":http-user-agent=\(agent)")
            }
            vlc.media = media
            if muted {
                let audio: VLCAudio? = vlc.audio
                if let audio, audio.volume > 0 { originalVolume = audio.volume }
                audio?.volume = 0
            }
        } else {
            mpv = MPVPlayback(url: url, direct: direct, cacheMS: cacheMS, muted: muted, userAgent: userAgent)
        }
    }

    func setMuted(_ muted: Bool) {
        mpv?.muted = muted
        if let vlc {
            let audio: VLCAudio? = vlc.audio
            audio?.volume = muted ? 0 : originalVolume
        }
    }

    func start() { mpv?.start(); vlc?.play() }
    func play() { mpv?.play(); vlc?.play() }
    func pause() { mpv?.pause(); vlc?.pause() }
    func stop(detach: Bool = true, completion: (() -> Void)? = nil) {
        if let mpv {
            pendingStops += 1
            self.mpv = nil
            mpv.stop { [self] in
                pendingStops -= 1
                guard pendingStops == 0 else { return }
                let waiters = stopWaiters
                stopWaiters.removeAll()
                waiters.forEach { $0() }
            }
        }
        vlc?.delegate = nil
        vlc?.stop()
        if detach { vlc?.drawable = nil }
        whenStopped(completion)
    }

    // Timeout, retry or close can start teardown before the view disappears.
    func whenStopped(_ completion: (() -> Void)?) {
        guard let completion else { return }
        if pendingStops == 0 { completion() }
        else { stopWaiters.append(completion) }
    }
}
