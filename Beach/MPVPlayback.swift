import AVFoundation
import BeachMPV
import Metal
import UIKit

@MainActor
final class MPVPlayback {
    private let surface = MPVSurface(frame: .zero)
    private let client = MPVClient()
    private let url: URL
    private var options: [String: String]
    private var started = false
    private var stopped = false
    private var teardownFinished = false
    private var backgrounded = false
    private var pipOnly = false
    private var wantsPlay = true
    private(set) var state = MPVClient.State()
    var onChange: (() -> Void)?
    private var pip: MPVPictureInPicture?
    var inPictureInPicture: Bool { pip?.active == true }

    init(url: URL, direct: Bool, cacheMS: Int, muted: Bool, userAgent: String? = nil) {
        self.url = url
        self.muted = muted
        let software = UserDefaults.standard.bool(forKey: PlaybackDecoder.compatibilityKey)
        options = [
            "config": "no", "idle": "yes", "keep-open": "yes", "vo": "gpu-next",
            "gpu-api": "vulkan", "gpu-context": "moltenvk", "hwdec": software ? "no" : "videotoolbox",
            // AVFoundation queues seconds of audio at the old speed (mpv #14483).
            // Keep scaletempo2 mounted for hitch-free speed changes, and limit queued old-speed audio.
            "ao": "audiounit,avfoundation", "audio-exclusive": "yes",
            "af": "scaletempo2", "audio-buffer": "0.05",
            "input-default-bindings": "no", "tls-verify": "yes",
            "cache": "yes", "cache-secs": String(max(0.3, Double(cacheMS) / 1000)),
            "demuxer-max-bytes": "32MiB", "demuxer-max-back-bytes": "8MiB",
            "sub-auto": "no", "audio-file-auto": "no", "sub-ass-override": "no",
            "save-position-on-quit": "no", "autoload-files": "no"
        ]
        if let ca = Bundle.main.path(forResource: "mpv-ca", ofType: "pem") { options["tls-ca-file"] = ca }
        if direct { options["user-agent"] = userAgent ?? RedirectTarget.playbackUserAgent }
        options.merge(MPVQualityOptions.current().options) { _, selected in selected }
    }

    var view: UIView { surface }
    var ready: Bool { state.ready && !failed && !ended && !stopped }
    var ended: Bool { state.ended }
    var failed: Bool { state.failed }
    var playing: Bool { ready && wantsPlay }
    var seekable: Bool { ready && state.seekable }
    var position: Double { state.position }
    private var seekID: UInt64 = 0
    var seekSettled: Bool { seekID != 0 && state.settledSeekID == seekID }
    var duration: Double { state.duration }
    var fps: Double { state.fps }
    var bytes: Int32 { Int32(truncatingIfNeeded: state.bytes) }
    var bufferedEnd: Double { state.buffered }
    var videoSize: CGSize { CGSize(width: state.width, height: state.height) }
    var displayed: Int32 { state.frames }
    var codec: String? { state.codec }
    var bitrate: Int? { state.bitrate }
    var rate: Float = 1 {
        didSet {
            guard rate != oldValue else { return }
            if started { client.setSpeed(Double(rate)) }
        }
    }
    var muted: Bool {
        didSet { if started { client.set("mute", muted ? "yes" : "no") } }
    }

    func start() {
        guard !started, !stopped, !backgrounded else { return }
        surface.whenReady { [weak self] layer in
            self?.open(layer)
        }
    }

    private func open(_ layer: CAMetalLayer) {
        guard !started, !stopped, !backgrounded else { return }
        started = true
        guard let device = MTLCreateSystemDefaultDevice() else {
            state.failed = true
            onChange?()
            return
        }
        layer.device = device
        layer.wantsExtendedDynamicRangeContent = true
        options["mute"] = muted ? "yes" : "no"
        options["pause"] = wantsPlay ? "no" : "yes"
        options["speed"] = String(rate)
        let address = Unmanaged.passUnretained(layer).toOpaque()
        client.start(url: url, options: options, window: Int64(Int(bitPattern: address))) { [weak self] result in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                let changed = self.state.ready != result.ready || self.state.failed != result.failed ||
                    self.state.ended != result.ended || self.state.subtitles != result.subtitles ||
                    self.state.audio != result.audio || self.state.aid != result.aid || self.state.sid != result.sid
                self.state = result
                if changed { self.onChange?() }
            }
        }
    }

    func play() {
        guard !stopped, !failed, !ended else { return }
        wantsPlay = true
        client.set("pause", "no")
        onChange?()
    }

    func pause() {
        guard wantsPlay else { return }
        wantsPlay = false
        client.set("pause", "yes")
        onChange?()
    }

    func seek(_ target: Double) {
        guard seekable, target.isFinite else { return }
        seekID &+= 1
        client.seek(min(duration, max(target, 0)), id: seekID)
    }

    func cancelPendingSeek() { client.cancelPendingSeek() }

    func selectAudio(_ id: Int32) { client.set("aid", String(id)) }

    func subtitles(id: Int32?, delay: Int) {
        if let id { client.set("sid", id < 0 ? "no" : String(id)) }
        client.set("sub-delay", String(Double(delay) * 0.1))
    }

    func useBackgroundPiP() {
        guard inPictureInPicture, !pipOnly else { return }
        // Keep decoded video available to AVKit without presenting to a
        // CAMetalLayer after iOS has revoked foreground GPU access.
        pipOnly = true
        client.set("vo", "null")
    }

    func background() {
        guard !backgrounded, !inPictureInPicture else { return }
        backgrounded = true
        surface.cancelStart()
        guard started else { return }
        client.set("vid", "no")
    }

    func foreground() {
        surface.updateDrawable()
        if pipOnly {
            pipOnly = false
            client.set("vo", "gpu-next")
        }
        guard backgrounded else { return }
        backgrounded = false
        guard started else { start(); return }
        client.set("vid", "auto")
    }

    func refreshSurface() {
        surface.updateDrawable()
        if started && !stopped && !backgrounded {
            surface.setNeedsLayout()
            surface.layoutIfNeeded()
        }
    }

    func togglePiP(onStop: @escaping () -> Void, onError: @escaping () -> Void) {
        if pip == nil { pip = MPVPictureInPicture(playback: self, host: surface) }
        pip?.onStop = onStop
        pip?.onError = onError
        pip?.toggle()
    }

    func snapshot() async -> UIImage? {
        guard ready, !backgrounded, let frame = await client.snapshot(), ready, !Task.isCancelled,
              let provider = CGDataProvider(data: frame.pixels as CFData) else { return nil }
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: frame.stride, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: flags), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }

    func stop(completion: (() -> Void)? = nil) {
        guard !teardownFinished else { completion?(); return }
        if !stopped {
            stopped = true
            surface.cancelStart()
            onChange = nil
            pip?.onStop = nil
            pip?.stop()
            pip = nil
        }
        guard started else {
            teardownFinished = true
            completion?()
            return
        }
        // The native window is an unretained pointer until mpv has finished destroying its renderer.
        client.stop { [self] in
            teardownFinished = true
            completion?()
        }
    }
}
