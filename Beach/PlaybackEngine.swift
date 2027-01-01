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
    private var vlcSession: BeachVLCPlayer?
    var vlc: VLCMediaPlayer? { vlcSession?.player }
    @Published private(set) var mpv: MPVPlayback?
    private var originalVolume: Int32 = 100
    private let stops = PlaybackStops()
    private var startedVLC = false
    private weak var routeSurface: UIView?

    init(kernel: PlaybackKernel = .current) {
        self.kernel = kernel
        vlcSession = kernel == .vlc ? BeachVLCPlayer() : nil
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
        if kernel == .vlc {
            // A source probe may retry on this engine while its previous
            // route is draining. Never reopen the player being stopped.
            if vlc == nil {
                vlcSession = BeachVLCPlayer()
                vlc?.drawable = routeSurface
            }
            guard let vlc else { return }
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

    private func playVLC() {
        guard let vlc else { return }
        stops.whenStopped { [weak self, weak vlc] in
            guard let self, let vlc, self.vlc === vlc else { return }
            startedVLC = true
            vlc.play()
        }
    }

    func start() { mpv?.start(); playVLC() }
    func play() { mpv?.play(); playVLC() }
    func pause() { mpv?.pause(); vlc?.pause() }
    func enqueueVLCSeek(_ work: DispatchWorkItem) { stops.vlcQueue.async(execute: work) }

    func stop(detach: Bool = true, completion: (() -> Void)? = nil) {
        if let mpv {
            let finish = stops.begin()
            self.mpv = nil
            mpv.stop(completion: finish)
        }
        if detach { routeSurface = nil }
        if let session = vlcSession {
            vlcSession = nil
            let vlc = session.player
            session.prepareForStop()
            if !detach { routeSurface = vlc.drawable as? UIView }
            // The queue exclusively owns shutdown. The main actor retains
            // the old player and its drawable until native close has returned.
            nonisolated(unsafe) let retired = session
            stops.stopVLC(started: startedVLC, close: { retired.stopAndWait() },
                          release: { vlc.drawable = nil })
            startedVLC = false
        }
        whenStopped(completion)
    }

    // Timeout, retry or close can start teardown before the view disappears.
    func whenStopped(_ completion: (() -> Void)?) {
        stops.whenStopped(completion)
    }
}
