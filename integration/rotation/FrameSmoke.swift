import AVFoundation
import SwiftUI
import UIKit

// The isolated simulator application links AVFoundation only. VLC is
// exercised by the full app build, so it must not supply any test images here.
@MainActor
final class VLCScrubReader {
    static var opens = 0
    static func whenStopped(_ completion: @escaping @MainActor () -> Void) { completion() }
    init(url: URL, direct: Bool, userAgent: String? = nil) { Self.opens += 1 }
    func image(seconds: Double, duration: Double) async -> UIImage? { nil }
    func stop(completion: (@MainActor () -> Void)? = nil) { completion?() }
}

@MainActor
final class MPVScrubReader {
    static var opens = 0
    static var modes = [Bool]()
    static var failKeyframe = false
    static func whenStopped(_ completion: @escaping @MainActor () -> Void) { completion() }
    init(url: URL, direct: Bool, userAgent: String? = nil) { Self.opens += 1 }
    func image(seconds: Double, duration: Double, keyframes: Bool) async -> (UIImage, Double)? {
        Self.modes.append(keyframes)
        // A cancelled backend can still deliver its last image.
        try? await Task.sleep(for: .milliseconds(120))
        if keyframes && Self.failKeyframe { return nil }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18)).image { _ in }
        return (image, keyframes ? floor(seconds / 8) * 8 : seconds)
    }
    func stop(completion: (@MainActor () -> Void)? = nil) { completion?() }
}

struct GesturePreferences { let timelineHaptic = false }
extension Color { static let sea = Color.mint }

@MainActor
enum FrameSmoke {
    enum Failure: Error {
        case missingFixture
        case wrongFrame(seconds: Double, luminance: UInt8?, unavailable: Bool)
        case staleImage
        case notCached
        case motion([Int])
        case noPreviewPixels(visible: Int, hidden: Int)
        case missingTimelineHeart
        case gridRecovery
        case fallbackLifecycle
    }

    static func run() async throws -> [UInt8] {
        guard let url = Bundle.main.url(forResource: "FrameFixture", withExtension: "mp4") else {
            throw Failure.missingFixture
        }
        let fixture = try Data(contentsOf: url)
        let server = VideoLoopback(total: Int64(fixture.count), mime: "video/mp4") { range in
            fixture[Int(range.lowerBound)..<Int(range.upperBound)]
        }
        defer { server.stop() }
        let remote = try await server.start()
        let client = VideoHTTP(url: remote)
        let probe = try await client.get(offset: 0, length: 16384, probe: true)
        let feed = try VideoFeed(http: client, probe: probe, namespace: "smoke", source: "fixture", title: "Smoke")
        try await VideoDisk.shared.clear(namespace: "smoke")
        let first = try await feed.read(0, speculative: true)
        guard first == fixture else { throw Failure.notCached }
        server.stop()
        client.cancel()
        // The original endpoint is now unavailable. AVFoundation can decode
        // both frames only if the loopback serves the saved block correctly.
        let playback = VideoLoopback(total: feed.total, mime: feed.mime) { try await feed.readRange($0) }
        defer { playback.stop() }
        let media = try await playback.start()
        let frames = ScrubFrames()
        guard timelineHasHeart(frames) else { throw Failure.missingTimelineHeart }
        frames.prepare(url: media, direct: false)
        var samples: [UInt8] = []
        for time in [1.0, 7.0] {
            frames.request(seconds: time, duration: 10)
            var level: UInt8?
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                if let image = frames.image?.cgImage,
                   let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    level = context.data?.load(as: UInt8.self)
                    if let level, (time < 5 ? level < 64 : level > 192) {
                        samples.append(level)
                        break
                    }
                }
            }
            guard samples.count == (time < 5 ? 1 : 2) else {
                throw Failure.wrongFrame(seconds: time, luminance: level, unavailable: frames.unavailable)
            }
        }
        frames.reset()
        guard frames.image == nil, frames.displayedTime == nil else { throw Failure.staleImage }
        try await sampleGrid(media)
        try await gridRecovery(feed)
        try await drag(frames, feed: feed)
        try await repeatedDrags(frames)
        try await fallbackAccuracy(frames)
        await feed.stop()
        try await VideoDisk.shared.clear(namespace: "smoke")
        guard frames.image == nil else { throw Failure.staleImage }
        return samples
    }

    private static func repeatedDrags(_ frames: ScrubFrames) async throws {
        MPVScrubReader.modes.removeAll()
        let vlcOpens = VLCScrubReader.opens
        let mpvOpens = MPVScrubReader.opens
        frames.prepare(url: URL(string: "http://127.0.0.1:8080/interactive.mkv")!, direct: false)
        defer { frames.reset() }
        for tick in 0..<100 {
            frames.request(seconds: Double(tick), duration: 180)
            frames.hide()
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(180))
        guard MPVScrubReader.opens == mpvOpens, frames.image == nil else { throw Failure.fallbackLifecycle }
        for tick in 0..<20 {
            frames.request(seconds: Double(tick), duration: 180, waitForRest: true)
            try await Task.sleep(for: .milliseconds(16))
        }
        guard MPVScrubReader.opens == mpvOpens else { throw Failure.fallbackLifecycle }
        frames.request(seconds: 11, duration: 180, waitForRest: true)
        for _ in 0..<80 {
            if MPVScrubReader.opens > mpvOpens { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        frames.hide()
        frames.request(seconds: 91, duration: 180, waitForRest: true)
        for _ in 0..<120 {
            if frames.displayedTime != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard VLCScrubReader.opens == vlcOpens, MPVScrubReader.opens == mpvOpens + 1,
              MPVScrubReader.modes.last == true,
              frames.displayedTime == 88, frames.image != nil else { throw Failure.fallbackLifecycle }
        frames.hide()
        frames.request(seconds: 27, duration: 180, cached: true)
        guard MPVScrubReader.opens == mpvOpens + 1 else { throw Failure.fallbackLifecycle }
        frames.releaseDecoders()
        frames.request(seconds: 41, duration: 180, cached: true)
        guard MPVScrubReader.opens == mpvOpens + 2 else { throw Failure.fallbackLifecycle }
        frames.hide()
        try await Task.sleep(for: .milliseconds(200))
        guard frames.displayedTime == nil, frames.image == nil else { throw Failure.staleImage }
    }

    private static func fallbackAccuracy(_ frames: ScrubFrames) async throws {
        let url = URL(fileURLWithPath: "/tmp/interactive.mkv")
        defer {
            frames.reset()
            MPVScrubReader.failKeyframe = false
        }
        for (target, fail) in [(13.0, false), (13.0, true), (8.033, false)] {
            frames.prepare(url: url, direct: false)
            MPVScrubReader.modes.removeAll()
            MPVScrubReader.failKeyframe = fail
            frames.request(seconds: 11, duration: 180)
            frames.request(seconds: target, duration: 180)
            // A usable nearby keyframe avoids a second software decode.
            for _ in 0..<100 {
                if frames.displayedTime != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard frames.displayedTime == (fail ? target : 8), frames.showingKeyframe == !fail,
                  !frames.unavailable, MPVScrubReader.modes == (fail ? [true, false] : [true])
            else { throw Failure.fallbackLifecycle }
            frames.hide()
            if target == 13 && !fail {
                frames.request(seconds: 8, duration: 180)
                guard frames.displayedTime == 8, frames.image != nil else { throw Failure.notCached }
            }
        }
        for duration in [20.0, 180.0] {
            frames.prepare(url: url, direct: false)
            MPVScrubReader.modes.removeAll()
            if duration < 30 { frames.request(seconds: 11, duration: duration) }
            frames.request(seconds: 13, duration: duration)
            for _ in 0..<100 {
                if frames.displayedTime == 8 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard frames.displayedTime == 8, MPVScrubReader.modes == [true] else { throw Failure.fallbackLifecycle }
        }
    }

    private static func gridRecovery(_ feed: VideoFeed) async throws {
        let grid = FrameBrowserReader()
        defer { grid.stop() }
        guard let timeline = FrameTimeline(duration: 3600) else { throw Failure.gridRecovery }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-grid.mp4")
        grid.start(timeline, url: missing, direct: false)
        for index in 0..<12 { grid.show(index) }
        for _ in 0..<120 {
            if grid.paused { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard grid.paused, grid.failed.count == 2, grid.active == nil else { throw Failure.gridRecovery }
        for index in 0..<12 { grid.hide(index) }

        // A slow MP4 index must have time to arrive before switching to the VLC test double.
        let available = ContinuousClock.now.advanced(by: .milliseconds(3250))
        let slow = VideoLoopback(total: feed.total, mime: feed.mime) { range in
            try await Task.sleep(until: available, clock: .continuous)
            return try await feed.readRange(range)
        }
        defer { slow.stop() }
        let url = try await slow.start()
        grid.show(0)
        grid.retry(timeline, url: url, direct: false)
        for _ in 0..<160 {
            if grid.images[0] != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard grid.images[0] != nil, grid.failed.isEmpty, !grid.paused else { throw Failure.gridRecovery }
    }

    private static func sampleGrid(_ url: URL) async throws {
        let grid = ScrubFrames()
        grid.prepare(url: url, direct: false)
        for time in [7.0, 1.0] {
            let frame: UIImage? = await withCheckedContinuation { result in
                grid.sample(seconds: time, duration: 10) { result.resume(returning: $0) }
            }
            guard let image = frame?.cgImage,
                  let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw Failure.wrongFrame(seconds: time, luminance: nil, unavailable: true) }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let level = context.data?.load(as: UInt8.self)
            guard let level, (time < 5 ? level < 64 : level > 192) else {
                throw Failure.wrongFrame(seconds: time, luminance: level, unavailable: false)
            }
        }
        var cancelled = 0
        grid.sample(seconds: 3, duration: 10) { if $0 == nil { cancelled += 1 } }
        grid.reset()
        guard cancelled == 1, grid.image == nil else { throw Failure.staleImage }
    }

    private static func drag(_ frames: ScrubFrames, feed: VideoFeed) async throws {
        // A cold request finishes after several drag events. The first decoded
        // frame must still appear, even as the finger continues to move.
        let slow = VideoLoopback(total: feed.total, mime: feed.mime) { range in
            try await Task.sleep(for: .milliseconds(150))
            return try await feed.readRange(range)
        }
        defer { slow.stop() }
        let url = try await slow.start()
        frames.prepare(url: url, direct: false)
        var displayed: Set<Int> = []
        for tick in 0...150 {
            let target = 1 + 7 * Double(tick) / 150
            frames.request(seconds: target, duration: 10)
            try await Task.sleep(for: .microseconds(16_667))
            if let time = frames.displayedTime, frames.image != nil {
                displayed.insert(Int(time))
            }
        }
        guard displayed.count >= 2, displayed.contains(where: { $0 >= 5 }) else {
            throw Failure.motion(displayed.sorted())
        }
        // Leave the target set as if the user held their finger at 8 seconds.
        for _ in 0..<100 {
            if let time = frames.displayedTime, abs(time - 8) < 0.1 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard let time = frames.displayedTime, abs(time - 8) < 0.1 else {
            throw Failure.motion(displayed.sorted())
        }
        let visible = previewPixels(frames, target: 8)
        frames.hide()
        let hidden = previewPixels(frames, target: nil)
        guard visible > 4_000, hidden == 0 else {
            throw Failure.noPreviewPixels(visible: visible, hidden: hidden)
        }

        // Release repeatedly in the dark half before the slow source responds.
        frames.prepare(url: url, direct: false)
        for tick in 0..<12 {
            let target = 1 + Double(tick) / 4
            frames.request(seconds: target, duration: 10)
            try await Task.sleep(for: .milliseconds(15))
            frames.request(seconds: target + 0.2, duration: 10)
            try await Task.sleep(for: .milliseconds(15))
            frames.hide()
            guard frames.image == nil, frames.displayedTime == nil else { throw Failure.staleImage }
        }
        try await Task.sleep(for: .milliseconds(500))
        guard frames.image == nil, frames.displayedTime == nil, !frames.unavailable else { throw Failure.staleImage }

        // A late cancellation must not prevent a new drag from showing the white half.
        frames.request(seconds: 7, duration: 10)
        for _ in 0..<100 {
            if let time = frames.displayedTime, abs(time - 7) < 0.1 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard let recovered = frames.displayedTime, abs(recovered - 7) < 0.1,
              previewPixels(frames, target: 7) > 4_000 else { throw Failure.staleImage }
        frames.reset()
    }

    private static func timelineHasHeart(_ frames: ScrubFrames) -> Bool {
        let mark = ViewingMark(id: UUID(), date: Date(), filmID: 1, sourceID: "1:a", title: "Test", position: 5)
        let timeline = PlayerTimeline(position: 5, duration: 10, bufferedEnd: 6, cached: nil, marks: [mark],
                                      seekable: true, preview: .constant(nil), frames: frames,
                                      showPreview: false, onEnd: { _ in }, onStep: { _ in })
            .frame(width: 600, height: 44).background(Color.black)
        let renderer = ImageRenderer(content: timeline)
        renderer.scale = 1
        // The midpoint heart must be visible just above the white playhead.
        guard let image = renderer.cgImage?.cropping(to: CGRect(x: 290, y: 0, width: 20, height: 20)),
              let context = CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 20, height: 20))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return stride(from: 0, to: 1600, by: 4).filter { i in
            pixels[i] > 180 && pixels[i + 1] < 145 && pixels[i + 2] > 50
        }.count > 15
    }

    // Measure the actual white image above the slider, not the time labels or
    // the thumb. A decoder-only test would miss an incorrectly clipped overlay.
    private static func previewPixels(_ frames: ScrubFrames, target: Double?) -> Int {
        let timeline = PlayerTimeline(position: 1, duration: 10, bufferedEnd: 2, cached: nil, marks: [],
                                      seekable: true, preview: .constant(target), frames: frames,
                                      showPreview: true, onEnd: { _ in }, onStep: { _ in })
            .frame(width: 600, height: 240, alignment: .bottom)
            .background(Color.black)
        let renderer = ImageRenderer(content: timeline)
        renderer.scale = 1
        let region = CGRect(x: 0, y: 0, width: 600, height: 175)
        guard let image = renderer.cgImage?.cropping(to: region),
              let context = CGContext(data: nil, width: 600, height: 175, bitsPerComponent: 8, bytesPerRow: 600,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return -1 }
        context.draw(image, in: region)
        guard let data = context.data else { return -1 }
        let bytes = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 600 * 175)
        return bytes.reduce(0) { $0 + ($1 > 192 ? 1 : 0) }
    }
}
