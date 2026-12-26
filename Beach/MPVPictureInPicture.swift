import AVKit
import AVFoundation
import UIKit

/// AVKit owns the system window. MPV remains the only audio, clock and video source.
@MainActor
final class MPVPictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
                                 AVPictureInPictureSampleBufferPlaybackDelegate {
    static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var active: Bool { controller != nil }
    var onError: (() -> Void)?
    var onStop: (() -> Void)?

    private weak var playback: MPVPlayback?
    private weak var host: UIView?
    private var controller: AVPictureInPictureController?
    private var display: AVSampleBufferDisplayLayer?
    private var frames: Task<Void, Never>?
    private var startup: Task<Void, Never>?

    init(playback: MPVPlayback, host: UIView) {
        self.playback = playback
        self.host = host
        super.init()
    }

    func toggle() {
        if active { stop(); return }
        guard Self.supported, let host, let container = host.superview, host.window != nil,
              playback != nil else { onError?(); return }

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = host.frame
        layer.videoGravity = .resizeAspect
        var clock: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                              sourceClock: CMClockGetHostTimeClock(),
                                              timebaseOut: &clock) == noErr, let clock else {
            onError?()
            return
        }
        layer.controlTimebase = clock
        // Leave the Metal layer in front while the first PiP frame is prepared.
        container.layer.insertSublayer(layer, below: host.layer)
        display = layer
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer,
                                                                 playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        controller = pip
        startup = Task { [weak self, weak pip] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let pip, self.controller === pip, !pip.isPictureInPictureActive else { return }
            self.finish(error: true)
        }
        frames = Task { [weak self, weak pip] in
            var requested = false
            var lastFrame: Double?
            var lastRate: Double?
            while !Task.isCancelled {
                guard let self, let pip, self.controller === pip, let playback = self.playback else { return }
                if playback.ended || playback.failed {
                    self.finish(error: playback.failed)
                    return
                }
                let position = playback.position
                let playing = playback.playing
                let rate = playing ? Double(playback.rate) : 0
                let time = CMTime(seconds: position, preferredTimescale: 600)
                let drift = abs(CMTimebaseGetTime(clock).seconds - position)
                if lastRate != rate || drift > 0.25 {
                    CMTimebaseSetTime(clock, time: time)
                    CMTimebaseSetRate(clock, rate: rate)
                    pip.invalidatePlaybackState()
                    lastRate = rate
                }
                let renderer = layer.sampleBufferRenderer
                if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
                    renderer.flush()
                    lastFrame = nil
                }
                // A slow readback drops frames instead of building up requests.
                if renderer.isReadyForMoreMediaData, lastFrame != position,
                   let image = await playback.snapshot()?.cgImage, !Task.isCancelled,
                   let sample = await Self.sample(image, time: time), !Task.isCancelled,
                   self.controller === pip {
                    renderer.enqueue(sample)
                    lastFrame = position
                }
                if !requested, lastFrame != nil, pip.isPictureInPicturePossible, self.controller === pip {
                    requested = true
                    pip.startPictureInPicture()
                }
                do { try await Task.sleep(for: .milliseconds(playing || !requested ? 50 : 150)) } catch { return }
            }
        }
    }

    func stop() { finish(error: false) }

    private func finish(error: Bool) {
        guard let pip = controller else { return }
        controller = nil
        frames?.cancel()
        frames = nil
        startup?.cancel()
        startup = nil
        pip.delegate = nil
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() }
        pip.contentSource = nil
        display?.sampleBufferRenderer.flush()
        display?.removeFromSuperlayer()
        display = nil
        if error { onError?() }
        onStop?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        startup?.cancel()
        startup = nil
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if controller === pip { finish(error: true) }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        if controller === pip { finish(error: false) }
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping @Sendable (Bool) -> Void) {
        completion(controller === pip && host?.window != nil)
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        guard controller === pip, let playback else { return }
        if playing { playback.play() } else { playback.pause() }
        pip.invalidatePlaybackState()
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool {
        playback?.playing != true
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        let duration = playback?.duration ?? 0
        return CMTimeRange(start: .zero, duration: duration.isFinite && duration > 0
                           ? CMTime(seconds: duration, preferredTimescale: 600) : .positiveInfinity)
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping @Sendable () -> Void) {
        defer { completion() }
        guard controller === pip, let playback, interval.seconds.isFinite else { return }
        playback.seek(min(playback.duration, max(0, playback.position + interval.seconds)))
        pip.invalidatePlaybackState()
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    // Bound the PiP working set. Downsample away from the main actor and use
    // display-immediately samples so a pause or backward seek cannot stall AVKit.
    private nonisolated static func sample(_ image: CGImage, time: CMTime) async -> CMSampleBuffer? {
        let scale = min(1, 720 / Double(max(image.width, image.height)))
        let width = max(2, Int(Double(image.width) * scale) & ~1)
        let height = max(2, Int(Double(image.height) * scale) & ~1)
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        var pixels: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  options, &pixels) == kCVReturnSuccess, let pixels,
              CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { return nil }
        do {
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: flags) else { return nil }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                           imageBuffer: pixels, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &result) == noErr, let result else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)
        (attachments as? [NSMutableDictionary])?.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        return result
    }
}
