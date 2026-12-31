import AVFoundation
import Combine
import UIKit

/// AVFoundation setup, tolerance changes and teardown may all block on the asset.
/// Never share an asset with a cancelled reader or touch it from the UI.
private actor NativeScrubReader {
    private var generator: AVAssetImageGenerator?
    private var asset: AVURLAsset?
    private var closed = false

    func read(url: URL, direct: Bool, userAgent: String?, seconds: Double, tolerance: CMTime) async -> (CGImage, Double)? {
        guard !closed, !Task.isCancelled else { return nil }
        if generator == nil {
            let options: [String: Any] = direct ? [AVURLAssetHTTPUserAgentKey: userAgent ?? RedirectTarget.playbackUserAgent] : [:]
            let source = AVURLAsset(url: url, options: options)
            asset = source
            let reader = AVAssetImageGenerator(asset: source)
            reader.appliesPreferredTrackTransform = true
            reader.maximumSize = CGSize(width: 384, height: 216)
            generator = reader
        }
        guard let generator else { return nil }
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        guard let sample = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)),
              !closed, sample.actualTime.seconds.isFinite else { return nil }
        return (sample.image, sample.actualTime.seconds)
    }

    func stop() {
        closed = true
        generator?.cancelAllCGImageGeneration()
        generator = nil
        asset?.cancelLoading()
        asset = nil
    }
}

/// Scrubbing never seeks the main player.
@MainActor
final class ScrubFrames: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var unavailable = false
    private(set) var displayedTime: Double?
    private(set) var showingKeyframe = false

    private var url: URL?
    private var native: NativeScrubReader?
    private var nativeDrain: Task<Void, Never>?
    private var fallback: MPVScrubReader?
    private var gridFallback: VLCScrubReader?
    private var direct = false
    private var userAgent: String?
    private var preferFallback = false
    private var duration: Double = 0
    private var pending: Task<Void, Never>?
    private var warmup: Task<Void, Never>?
    private var refine: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var warning: AnyCancellable?
    private var target: Double?
    private var moved = false
    private var settled = false
    private var waitForRest = false
    private var serial = 0
    private var thumbnail: ((UIImage?) -> Void)?
    private(set) var sampleTime: Double?

    private struct Frame {
        let time: Double
        let image: UIImage
        let cost: Int
        var keyframe = false
    }
    private var frames: [Frame] = []

    init() {
        warning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.hide()
                    self?.frames.removeAll()
                    self?.discardNative()
                }
            }
    }

    func prepare(url: URL, direct: Bool, userAgent: String? = nil) {
        reset()
        self.direct = direct
        self.userAgent = userAgent
        preferFallback = ["mkv", "webm", "avi"].contains(url.pathExtension.lowercased())
        self.url = url
    }

    func request(seconds: Double, duration: Double, waitForRest: Bool = false) {
        guard url != nil, seconds.isFinite, duration.isFinite, duration > 0 else { return }
        let began = target == nil
        let time = min(max(0, seconds), max(0, duration - 0.05))
        guard target != time || self.waitForRest != waitForRest else { return }
        moved = !began
        self.waitForRest = waitForRest
        self.duration = duration
        target = time
        settled = false
        refine?.cancel()
        if unavailable { unavailable = false }
        // The finger often moves many seconds between decoded frames. Keep the
        // last sample visible until a better one arrives, even on a cache miss.
        if let index = frames.indices.min(by: { abs(frames[$0].time - time) < abs(frames[$1].time - time) }),
           abs(frames[index].time - time) <= min(8, max(0.25, duration / 500)) {
            let cached = frames.remove(at: index)
            frames.append(cached)
            show(cached)
        }
        // A quick seek needs no decoder. Moving the finger does not restart this delay.
        if began && !waitForRest {
            warmup = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
                guard let self, !Task.isCancelled, self.target != nil else { return }
                self.warmup = nil
                self.pump()
            }
        } else { pump() }
        refine = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, !Task.isCancelled, self.target == time else { return }
            self.settled = true
            // Never starve the first image by cancelling every time input slows.
            self.pump()
        }
    }

    // The grid reads immediately and retains its own VLC fallback.
    func sample(seconds: Double, duration: Double, completion: @escaping (UIImage?) -> Void) {
        guard url != nil, pending == nil else { completion(nil); return }
        self.duration = duration
        target = seconds
        sampleTime = nil
        thumbnail = completion
        pump()
    }

    private func pump() {
        guard warmup == nil, pending == nil, let time = target, let url else { return }
        // On a picture swipe, moving between targets must not start another decoder read.
        guard thumbnail != nil || !waitForRest || settled else { return }
        let settledTolerance = showingKeyframe ? 0.0 : 0.04
        if let displayedTime, abs(displayedTime - time) <= (settled ? settledTolerance : 0.25) { return }
        if preferFallback {
            if thumbnail != nil {
                if gridFallback == nil { gridFallback = VLCScrubReader(url: url, direct: direct, userAgent: userAgent) }
            } else if fallback == nil {
                fallback = MPVScrubReader(url: url, direct: direct, userAgent: userAgent)
            }
        } else if native == nil {
            native = NativeScrubReader()
        }
        let useFallback = preferFallback
        // A stationary press and short clips need only one exact MPV read.
        let precise = thumbnail == nil && (settled || (useFallback && (!moved || duration < 30)))
        let radius = thumbnail == nil ? min(8, max(0.5, duration / 250)) : min(2, duration / 10)
        let tolerance = precise ? CMTime.zero : CMTime(seconds: radius, preferredTimescale: 600)
        serial &+= 1
        let ticket = serial
        pending = Task { [weak self, native, fallback, gridFallback, duration, direct, userAgent] in
            guard self?.serial == ticket, !Task.isCancelled else { return }
            let result: Frame?
            if useFallback {
                if let gridFallback {
                    if let picture = await gridFallback.image(seconds: time, duration: duration), let cg = picture.cgImage {
                        result = Frame(time: time, image: picture, cost: cg.bytesPerRow * cg.height)
                    } else { result = nil }
                } else if let (picture, actual) = await fallback?.image(seconds: time, duration: duration, keyframes: !precise),
                          let cg = picture.cgImage {
                    result = Frame(time: actual, image: picture, cost: cg.bytesPerRow * cg.height, keyframe: !precise)
                } else { result = nil }
            } else if let (cg, actual) = await native?.read(url: url, direct: direct, userAgent: userAgent,
                                                            seconds: time, tolerance: tolerance) {
                result = Frame(time: actual, image: UIImage(cgImage: cg),
                               cost: cg.bytesPerRow * cg.height)
            } else { result = nil }
            guard let self, !Task.isCancelled, self.serial == ticket else { return }
            self.complete(result, time: time, precise: precise, usedFallback: useFallback)
        }
        let limit = useFallback ? 6 : (thumbnail == nil ? 3 : 7)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            guard let self, self.serial == ticket else { return }
            self.cancelRead()
            self.complete(nil, time: time, precise: precise, usedFallback: useFallback)
        }
    }

    private func complete(_ frame: Frame?, time: Double, precise: Bool, usedFallback: Bool) {
        timeout?.cancel()
        timeout = nil
        pending = nil
        guard let latest = target else { return }
        if let completion = thumbnail {
            if frame == nil && !usedFallback {
                discardNative()
                preferFallback = true
                pump()
                return
            }
            // One timeout must not force the rest of the grid through a failing decoder.
            if frame == nil && usedFallback {
                preferFallback = false
            }
            sampleTime = frame?.time
            thumbnail = nil
            target = nil
            completion(frame?.image)
            return
        }
        if let frame {
            remember(frame)
            let previousError = displayedTime.map { abs($0 - latest) } ?? .infinity
            if (precise && time == latest && showingKeyframe) || abs(frame.time - latest) <= previousError {
                show(frame)
            }
        } else if !usedFallback && (image == nil || !precise) {
            discardNative()
            preferFallback = true
            pump()
            return
        } else if time == latest {
            unavailable = image == nil
        }
        // A slow keyframe can arrive after the settle timer has already fired.
        if time != latest || (!precise && settled) { pump() }
    }

    private func show(_ frame: Frame) {
        displayedTime = frame.time
        showingKeyframe = frame.keyframe
        if unavailable { unavailable = false }
        image = frame.image
    }

    private func remember(_ frame: Frame) {
        frames.removeAll { abs($0.time - frame.time) < 0.04 }
        frames.append(frame)
        var bytes = frames.reduce(0) { $0 + $1.cost }
        while bytes > 12 * 1024 * 1024 || frames.count > 48 {
            bytes -= frames.removeFirst().cost
        }
    }

    private func discardNative() {
        guard let native else { return }
        self.native = nil
        let previous = nativeDrain
        nativeDrain = Task.detached(priority: .userInitiated) {
            await native.stop()
            await previous?.value
        }
    }

    private func cancelRead() {
        serial &+= 1
        warmup?.cancel()
        warmup = nil
        timeout?.cancel()
        timeout = nil
        if let pending {
            if !preferFallback { discardNative() }
            // AVFoundation may synchronously run a cancellation handler.
            let previous = nativeDrain
            nativeDrain = Task.detached(priority: .userInitiated) {
                pending.cancel()
                await previous?.value
                await pending.value
            }
        }
        pending = nil
        fallback?.stop()
        fallback = nil
        gridFallback?.stop()
        gridFallback = nil
    }

    func hide() {
        cancelRead()
        let completion = thumbnail
        thumbnail = nil
        refine?.cancel()
        refine = nil
        image = nil
        displayedTime = nil
        showingKeyframe = false
        target = nil
        unavailable = false
        completion?(nil)
    }

    func reset(completion: (@MainActor () -> Void)? = nil) {
        let cancelledWarmup = warmup
        let cancelledRefine = refine
        hide()
        frames.removeAll()
        discardNative()
        url = nil
        userAgent = nil
        guard let completion else { return }
        // hide() detaches both fallbacks. Their drain chains also cover stops
        // initiated earlier by cancellation, timeouts, or a failed read.
        var remaining = 3
        let finished: @MainActor () -> Void = {
            remaining -= 1
            if remaining == 0 { completion() }
        }
        MPVScrubReader.whenStopped(finished)
        VLCScrubReader.whenStopped(finished)
        // cancelRead keeps pending in the drain even after a timeout or hide.
        let drain = nativeDrain
        Task { @MainActor in
            await drain?.value
            await cancelledWarmup?.value
            await cancelledRefine?.value
            finished()
        }
    }
}

/// This reader never controls the playback surface. Only one seek is in flight.
@MainActor
final class FrameBrowserReader: ObservableObject {
    @Published private(set) var images = [Int: UIImage]()
    @Published private(set) var failed = Set<Int>()
    private let reader = ScrubFrames()
    private var queue = FrameQueue()
    private var order = [Int]()
    @Published private(set) var active: Int?
    @Published private(set) var paused = false
    private var misses = 0
    private(set) var times = [Int: Double]()
    private var timeline: FrameTimeline?
    private var delay: Task<Void, Never>?
    private var releasePlayer: (@MainActor () -> Void)?

    func start(_ timeline: FrameTimeline, url: URL, direct: Bool, userAgent: String? = nil,
               session: BeachSession?) {
        guard !Task.isCancelled, session?.erased != true, session?.waitingForPlayerTeardown != true else { return }
        if let session, releasePlayer == nil {
            let token = UUID()
            session.registerActivePlayer(token, stopPreview: { [self] in stop() })
            releasePlayer = { [weak session] in session?.unregisterActivePlayer(token) }
        }
        self.timeline = timeline
        reader.prepare(url: url, direct: direct, userAgent: userAgent)
        for index in queue.visible.sorted() { show(index) }
    }

    func stop() {
        timeline = nil
        delay?.cancel()
        delay = nil
        active = nil
        let release = releasePlayer
        releasePlayer = nil
        reader.reset(completion: release)
    }

    func show(_ index: Int) {
        queue.show(index, cached: active == index || images[index] != nil || failed.contains(index))
        schedule()
    }

    func hide(_ index: Int) { queue.hide(index) }

    func retry(_ timeline: FrameTimeline, url: URL, direct: Bool, userAgent: String? = nil,
               session: BeachSession?) {
        stop()
        misses = 0
        paused = false
        failed.removeAll()
        start(timeline, url: url, direct: direct, userAgent: userAgent, session: session)
    }

    private func schedule() {
        guard timeline != nil, active == nil, delay == nil, !paused else { return }
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            self?.delay = nil
            self?.read()
        }
    }

    private func read() {
        guard let timeline, let index = queue.next() else { return }
        active = index
        reader.sample(seconds: timeline.seconds(at: index), duration: timeline.duration) { [weak self] image in
            guard let self, self.active == index else { return }
            self.active = nil
            if let image {
                self.misses = 0
                self.times[index] = self.reader.sampleTime
                self.images[index] = image
                self.order.append(index)
                while self.order.count > 32,
                      let first = self.order.firstIndex(where: { !self.queue.visible.contains($0) }) {
                    let evicted = self.order.remove(at: first)
                    self.images[evicted] = nil
                    self.times[evicted] = nil
                }
            } else {
                self.failed.insert(index)
                self.misses += 1
                if self.misses >= 2 {
                    self.paused = true
                    self.reader.reset()
                    return
                }
            }
            self.schedule()
        }
    }
}
