import AVFoundation
import Metal
import UIKit

private final class MPVSurface: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metal: CAMetalLayer { layer as! CAMetalLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? traitCollection.displayScale
        guard bounds.width > 0, bounds.height > 0, scale > 0 else { return }
        metal.contentsScale = scale
        metal.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    }
}

@MainActor
final class MPVPlayback {
    private let surface = MPVSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    private let client = MPVClient()
    private let url: URL
    private var options: [String: String]
    private var started = false
    private var stopped = false
    private var backgrounded = false
    private var pipOnly = false
    private var wantsPlay = true
    private(set) var state = MPVClient.State()
    var onChange: (() -> Void)?
    private var pip: MPVPictureInPicture?
    var inPictureInPicture: Bool { pip?.active == true }

    init(url: URL, direct: Bool, cacheMS: Int, muted: Bool) {
        self.url = url
        self.muted = muted
        let software = UserDefaults.standard.bool(forKey: PlaybackDecoder.compatibilityKey)
        options = [
            "config": "no", "idle": "yes", "keep-open": "yes", "vo": "gpu-next",
            "gpu-api": "vulkan", "gpu-context": "moltenvk", "hwdec": software ? "no" : "videotoolbox",
            "ao": "avfoundation,audiounit", "input-default-bindings": "no", "tls-verify": "yes",
            "cache": "yes", "cache-secs": String(max(0.3, Double(cacheMS) / 1000)),
            "demuxer-max-bytes": "32MiB", "demuxer-max-back-bytes": "8MiB",
            "sub-auto": "no", "audio-file-auto": "no", "sub-ass-override": "no",
            "save-position-on-quit": "no", "autoload-files": "no"
        ]
        if let ca = Bundle.main.path(forResource: "mpv-ca", ofType: "pem") { options["tls-ca-file"] = ca }
        if direct { options["user-agent"] = RedirectTarget.playbackUserAgent }
        options.merge(MPVQualityOptions.current().options) { _, selected in selected }
        surface.metal.device = MTLCreateSystemDefaultDevice()
        surface.metal.wantsExtendedDynamicRangeContent = true
        surface.layoutIfNeeded()
    }

    var view: UIView { surface }
    var ready: Bool { state.ready && !failed && !ended && !stopped }
    var ended: Bool { state.ended }
    var failed: Bool { state.failed }
    var playing: Bool { ready && wantsPlay }
    var seekable: Bool { ready && state.seekable }
    var position: Double { state.position }
    var duration: Double { state.duration }
    var fps: Double { state.fps }
    var bytes: Int32 { Int32(truncatingIfNeeded: state.bytes) }
    var bufferedEnd: Double { state.buffered }
    var videoSize: CGSize { CGSize(width: state.width, height: state.height) }
    var displayed: Int32 { state.frames }
    var codec: String? { state.codec }
    var bitrate: Int? { state.bitrate }
    var rate: Float = 1 {
        didSet { if started { client.set("speed", String(rate)) } }
    }
    var muted: Bool {
        didSet { if started { client.set("mute", muted ? "yes" : "no") } }
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        options["mute"] = muted ? "yes" : "no"
        options["pause"] = wantsPlay ? "no" : "yes"
        options["speed"] = String(rate)
        let address = Unmanaged.passUnretained(surface.metal).toOpaque()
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
        client.seek(min(duration, max(target, 0)))
    }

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
        client.set("vid", "no")
    }

    func foreground() {
        if pipOnly {
            pipOnly = false
            surface.setNeedsLayout()
            client.set("vo", "gpu-next")
        }
        guard backgrounded else { return }
        backgrounded = false
        surface.setNeedsLayout()
        client.set("vid", "auto")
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

    func stop() {
        guard !stopped else { return }
        stopped = true
        onChange = nil
        pip?.onStop = nil
        pip?.stop()
        pip = nil
        // The native window is an unretained pointer until mpv has finished destroying its renderer.
        client.shutdown { [surface] in DispatchQueue.main.async { withExtendedLifetime(surface) {} } }
    }
}
