import AVFoundation
import Combine
import UIKit

/// One generator per playing URL. Scrubbing never seeks the main player.
@MainActor
final class ScrubFrames: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var unavailable = false
    private(set) var displayedTime: Double?

    private var asset: AVURLAsset?
    private var generator: AVAssetImageGenerator?
    private var fallback: VLCScrubReader?
    private var direct = false
    private var preferVLC = false
    private var duration: Double = 0
    private var pending: Task<Void, Never>?
    private static let cleanup = DispatchQueue(label: "app.beach.preview.cleanup", qos: .userInitiated)
    private var warmup: Task<Void, Never>?
    private var refine: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var warning: AnyCancellable?
    private var target: Double?
    private var settled = false
    private var serial = 0
    private var thumbnail: ((UIImage?) -> Void)?
    private(set) var sampleTime: Double?

    private struct Frame {
        let time: Double
        let image: UIImage
        let cost: Int
    }
    private var frames: [Frame] = []

    init() {
        warning = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.hide()
                    self?.frames.removeAll()
                    self?.generator = nil
                }
            }
    }

    private var assetOptions: [String: Any] {
        direct ? [AVURLAssetHTTPUserAgentKey: RedirectTarget.playbackUserAgent] : [:]
    }

    func prepare(url: URL, direct: Bool) {
        reset()
        self.direct = direct
        preferVLC = ["mkv", "webm", "avi"].contains(url.pathExtension.lowercased())
        // Signed CDN requests must match the User-Agent used to resolve the STRM.
        asset = AVURLAsset(url: url, options: assetOptions)
    }

    func request(seconds: Double, duration: Double) {
        guard asset != nil, seconds.isFinite, duration.isFinite, duration > 0 else { return }
        let time = min(max(0, seconds), max(0, duration - 0.05))
        guard target != time else { return }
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
        // While moving, keep at most one read in flight and coalesce all intermediate targets.
        pump()
        refine = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, self.target == time else { return }
            self.settled = true
            // Never starve the first image by cancelling every time input slows.
            self.pump()
        }
    }

    // A separate reader for the grid reuses the same decoder, fallback and timeout
    // logic as scrubbing, but needs exactly one result and no refinement pass.
    func sample(seconds: Double, duration: Double, completion: @escaping (UIImage?) -> Void) {
        guard asset != nil, pending == nil else { completion(nil); return }
        self.duration = duration
        target = seconds
        sampleTime = nil
        thumbnail = completion
        pump()
    }

    private func pump() {
        guard pending == nil, let time = target, let asset else { return }
        if let displayedTime, abs(displayedTime - time) <= (settled ? 0.04 : 0.25) { return }
        if preferVLC {
            if fallback == nil, thumbnail == nil {
                // Skip brief taps. Do not restart the delay while the finger moves.
                guard warmup == nil else { return }
                warmup = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
                    guard let self, self.target != nil else { return }
                    self.warmup = nil
                    self.fallback = VLCScrubReader(url: asset.url, direct: self.direct)
                    self.pump()
                }
                return
            }
            if fallback == nil { fallback = VLCScrubReader(url: asset.url, direct: direct) }
        } else if generator == nil {
            let reader = AVAssetImageGenerator(asset: asset)
            reader.appliesPreferredTrackTransform = true
            reader.maximumSize = CGSize(width: 384, height: 216)
            generator = reader
        }
        let precise = settled && thumbnail == nil
        let useVLC = preferVLC
        let radius = thumbnail == nil ? min(8, max(0.5, duration / 250)) : min(2, duration / 10)
        let tolerance = precise ? CMTime.zero : CMTime(seconds: radius, preferredTimescale: 600)
        generator?.requestedTimeToleranceBefore = tolerance
        generator?.requestedTimeToleranceAfter = tolerance
        serial &+= 1
        let ticket = serial
        pending = Task { [weak self, generator, fallback, duration] in
            guard self?.serial == ticket, !Task.isCancelled else { return }
            let result: Frame?
            if useVLC {
                if let picture = await fallback?.image(seconds: time, duration: duration), let cg = picture.cgImage {
                    result = Frame(time: time, image: picture, cost: cg.bytesPerRow * cg.height)
                } else { result = nil }
            } else if let generator,
                      let sample = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)),
                      sample.actualTime.seconds.isFinite {
                let cg = sample.image
                result = Frame(time: sample.actualTime.seconds, image: UIImage(cgImage: cg),
                               cost: cg.bytesPerRow * cg.height)
            } else { result = nil }
            guard let self, !Task.isCancelled, self.serial == ticket else { return }
            self.complete(result, time: time, precise: precise, usedVLC: useVLC)
        }
        let limit = useVLC ? 6 : (thumbnail == nil ? 3 : 7)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            guard let self, self.serial == ticket else { return }
            self.cancelRead()
            self.complete(nil, time: time, precise: precise, usedVLC: useVLC)
        }
    }

    private func complete(_ frame: Frame?, time: Double, precise: Bool, usedVLC: Bool) {
        timeout?.cancel()
        timeout = nil
        pending = nil
        guard let latest = target else { return }
        if let completion = thumbnail {
            if frame == nil && !usedVLC {
                generator = nil
                preferVLC = true
                pump()
                return
            }
            // One timeout must not force the rest of the grid through a failing decoder.
            if frame == nil && usedVLC {
                preferVLC = false
                if let url = asset?.url { asset = AVURLAsset(url: url, options: assetOptions) }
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
            if abs(frame.time - latest) <= previousError { show(frame) }
        } else if !usedVLC && (image == nil || !precise) {
            preferVLC = true
            pump()
            return
        } else if time == latest {
            unavailable = image == nil
        }
        if time != latest || (!precise && settled && !usedVLC) { pump() }
    }

    private func show(_ frame: Frame) {
        displayedTime = frame.time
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

    private func cancelRead() {
        serial &+= 1
        warmup?.cancel()
        warmup = nil
        timeout?.cancel()
        timeout = nil
        if let pending, let generator, !preferVLC {
            // Cancellation can synchronously run AVFoundation handlers. Never
            // reuse this generator for the next gesture after handing it off.
            self.generator = nil
            Self.cleanup.async {
                pending.cancel()
                generator.cancelAllCGImageGeneration()
            }
        } else {
            pending?.cancel()
        }
        pending = nil
        fallback?.stop()
        fallback = nil
    }

    func hide() {
        cancelRead()
        let completion = thumbnail
        thumbnail = nil
        refine?.cancel()
        refine = nil
        image = nil
        displayedTime = nil
        target = nil
        unavailable = false
        completion?(nil)
    }

    func reset() {
        hide()
        frames.removeAll()
        generator = nil
        if let asset { Self.cleanup.async { asset.cancelLoading() } }
        asset = nil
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

    func start(_ timeline: FrameTimeline, url: URL, direct: Bool) {
        self.timeline = timeline
        reader.prepare(url: url, direct: direct)
        for index in queue.visible.sorted() { show(index) }
    }

    func stop() {
        timeline = nil
        delay?.cancel()
        delay = nil
        active = nil
        reader.reset()
    }

    func show(_ index: Int) {
        queue.show(index, cached: active == index || images[index] != nil || failed.contains(index))
        schedule()
    }

    func hide(_ index: Int) { queue.hide(index) }

    func retry(_ timeline: FrameTimeline, url: URL, direct: Bool) {
        stop()
        misses = 0
        paused = false
        failed.removeAll()
        start(timeline, url: url, direct: direct)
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
