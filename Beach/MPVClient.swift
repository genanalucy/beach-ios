import Foundation
@_implementationOnly import Libmpv

/// Every call into libmpv, including final teardown, lives on one worker.
/// The UI consumes value snapshots and never waits for the media thread.
public final class MPVClient: @unchecked Sendable {
    public init() {}

    public struct Track: Equatable, Sendable {
        public let id: Int32
        public let name: String
    }
    public struct State: Sendable {
        public init() {}
        public var ready = false, failed = false, ended = false, seekable = false
        public var settledSeekID: UInt64 = 0
        public var position = 0.0, duration = 0.0, buffered = 0.0, fps = 0.0
        public var width = 0, height = 0, dropped = 0, bytes: Int64 = 0
        public var frames: Int32 = 0
        public var codec: String?, hardware: String?, bitrate: Int?
        public var audioOutput: String?
        public var pausedForCache = false
        public var audioProgressGapMS = 0
        public var audio: [Track] = [], subtitles: [Track] = []
        public var aid: Int32 = -1, sid: Int32 = -1
    }
    public struct Frame: Sendable {
        public let width: Int, height: Int, stride: Int
        public let pixels: Data
    }

    private let queue = DispatchQueue(label: "app.beach.mpv", qos: .userInitiated)
    private var handle: OpaquePointer?
    private var poll: DispatchSourceTimer?
    private var pollIntervalMS = 100
    private var state = State()
    private var refreshTracks = true
    private var lastStats = Date.distantPast
    private var lastTraffic = ProcessInfo.processInfo.systemUptime
    private var pendingSeek: (seconds: Double, keyframes: Bool, id: UInt64)?
    private var acceptedSeekID: UInt64?
    private var videoEnabled = true
    private var audioGap = AudioProgressGap()

    public func start(url: URL, options: [String: String], window: Int64?,
                      update: @escaping @Sendable (State) -> Void) {
        start(url: url, options: options, window: window, pollIntervalMS: 100, update: update)
    }

    public func start(url: URL, options: [String: String], window: Int64?, pollIntervalMS: Int,
                      update: @escaping @Sendable (State) -> Void) {
        queue.async { [self] in
            guard handle == nil, let core = mpv_create() else {
                state.failed = true
                update(state)
                return
            }
            handle = core
            var valid = true
            for (key, value) in options {
                let result = mpv_set_option_string(core, key, value)
                if result < 0 && ["vo", "gpu-api", "gpu-context", "tls-verify", "tls-ca-file"].contains(key) {
                    valid = false
                }
            }
            if var window {
                valid = valid && mpv_set_option(core, "wid", MPV_FORMAT_INT64, &window) >= 0
            }
            guard valid, mpv_initialize(core) >= 0 else {
                mpv_destroy(core)
                handle = nil
                state.failed = true
                update(state)
                return
            }
            let path = url.isFileURL ? url.path : url.absoluteString
            guard command(["loadfile", path, "replace"]) else {
                state.failed = true
                update(state)
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.pollIntervalMS = max(1, pollIntervalMS)
            poll = timer
            schedulePoll()
            timer.setEventHandler { [weak self] in
                guard let self, self.handle != nil else { return }
                self.readEvents()
                update(self.state)
                if self.state.failed || self.state.ended { self.poll?.cancel() }
            }
            timer.resume()
        }
    }

    private func schedulePoll() {
        poll?.schedule(deadline: .now(), repeating: .milliseconds(pollIntervalMS),
                       leeway: .milliseconds(min(10, pollIntervalMS / 10)))
    }

    /// A paused preview can stay warm without polling at display frequency.
    public func idlePreview() {
        queue.async { [self] in
            guard handle != nil, pollIntervalMS < 100 else { return }
            poll?.schedule(deadline: .now() + 1, repeating: .seconds(1))
        }
    }

    public func set(_ property: String, _ value: String) {
        queue.async { [self] in
            guard let handle else { return }
            if property == "vid" { videoEnabled = value != "no" }
            mpv_set_property_string(handle, property, value)
        }
    }

    public func setSpeed(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }
        queue.async { [self] in
            guard let handle else { return }
            var value = rate
            mpv_set_property_async(handle, 0, "speed", MPV_FORMAT_DOUBLE, &value)
        }
    }

    public func seek(_ seconds: Double, keyframes: Bool = false, id: UInt64 = 0) {
        guard seconds.isFinite else { return }
        queue.async { [self] in
            guard handle != nil, !state.failed, !state.ended else { return }
            pendingSeek = (max(0, seconds), keyframes, id)
            // The main player coalesces seeks until its regular clock sample.
            // An offscreen reader already coalesces gestures before calling us.
            guard pollIntervalMS < 100 else { return }
            if state.ready { flushSeek() }
            schedulePoll()
        }
    }

    /// Only withdraw a seek that the poller has not sent to libmpv yet.
    public func cancelPendingSeek() {
        queue.async { [self] in pendingSeek = nil }
    }

    @MainActor public func stop(completion: (@MainActor () -> Void)? = nil) {
        shutdown {
            DispatchQueue.main.async { completion?() }
        }
    }

    public func shutdown(completion: @escaping @Sendable () -> Void = {}) {
        queue.async { [self] in
            poll?.cancel()
            poll = nil
            pendingSeek = nil
            acceptedSeekID = nil
            if let handle { mpv_terminate_destroy(handle) }
            handle = nil
            completion()
        }
    }

    private func command(_ args: [String], id: UInt64 = 0) -> Bool {
        guard let handle else { return false }
        let words = args.map { strdup($0) }
        defer { words.forEach { free($0) } }
        var argv = words.map { UnsafePointer<CChar>($0) } + [nil]
        return mpv_command_async(handle, id, &argv) >= 0
    }

    private func string(_ key: String) -> String? {
        guard let handle, let result = mpv_get_property_string(handle, key) else { return nil }
        defer { mpv_free(result) }
        return String(validatingCString: result)
    }

    private func number(_ key: String) -> Double {
        guard let text = string(key), let value = Double(text), value.isFinite else { return 0 }
        return max(0, value)
    }

    private func flushSeek() {
        guard let seek = pendingSeek else { return }
        audioGap.reset()
        pendingSeek = nil
        let sent = command(["seek", String(seek.seconds), seek.keyframes ? "absolute+keyframes" : "absolute+exact"],
                           id: seek.id)
        if !sent && pollIntervalMS < 100 { state.failed = true }
    }

    private func readEvents() {
        guard let handle else { return }
        state.pausedForCache = false
        var restarted = false
        while let event = mpv_wait_event(handle, 0)?.pointee, event.event_id != MPV_EVENT_NONE {
            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                state.ready = true
                refreshTracks = true
            case MPV_EVENT_PLAYBACK_RESTART:
                restarted = true
            case MPV_EVENT_END_FILE:
                let reason = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee.reason
                if reason == MPV_END_FILE_REASON_ERROR { state.failed = true }
                if reason == MPV_END_FILE_REASON_EOF { state.ended = true }
            case MPV_EVENT_COMMAND_REPLY:
                if event.error < 0 && !state.ready { state.failed = true }
                if event.reply_userdata != 0 && event.error >= 0 { acceptedSeekID = event.reply_userdata }
            case MPV_EVENT_SHUTDOWN:
                state.failed = true
            default: break
            }
        }
        guard state.ready, !state.failed, !state.ended else { return }
        if pendingSeek != nil {
            flushSeek()
            return
        }
        state.ended = string("eof-reached") == "yes"
        let prior = state.position
        // An async command reply can precede the first usable post-seek clock.
        let settled = acceptedSeekID != nil && string("seeking") == "no"
        let clock = string("time-pos").flatMap(Double.init)
        state.position = clock.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        if settled, let acceptedSeekID, clock?.isFinite == true {
            state.settledSeekID = acceptedSeekID
            self.acceptedSeekID = nil
        }
        state.duration = number("duration")
        state.seekable = state.duration > 0 && string("seekable") == "yes"
        state.buffered = min(state.duration, state.position + number("demuxer-cache-duration"))
        // Only inspect the audio clock when playback time has stopped moving.
        // Neither time-pos nor the frame counter measures screen presentation.
        if videoEnabled, state.frames > 0, !restarted, !state.ended, state.position == prior,
           string("pause") == "no", string("seeking") == "no" {
            let cachePause = string("paused-for-cache")
            state.pausedForCache = cachePause == "yes"
            if cachePause == "no", state.position > 0, state.fps >= 10, number("speed") >= 1,
               let audio = string("audio-pts").flatMap(Double.init) {
                let ms = audioGap.sample(audio: audio, at: ProcessInfo.processInfo.systemUptime)
                state.audioProgressGapMS = max(state.audioProgressGapMS, ms)
            } else {
                audioGap.reset()
            }
        } else {
            audioGap.reset()
        }
        if videoEnabled, (restarted || state.position != prior || state.frames == 0),
           string("vo-configured") == "yes", string("seeking") != "yes",
           string("video-out-params/w") != nil, string("estimated-frame-number") != nil || restarted || state.position > 0 {
            state.frames &+= 1
        }
        guard refreshTracks || Date().timeIntervalSince(lastStats) > 0.8 else { return }
        lastStats = Date()
        state.width = Int(string("dwidth") ?? "") ?? 0
        state.height = Int(string("dheight") ?? "") ?? 0
        state.fps = number("estimated-vf-fps")
        if state.fps <= 0 { state.fps = number("container-fps") }
        // stream-pos includes seeks. Integrate the one-second network speed
        // estimate only for streams without Beach's own byte counter.
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(1, max(0, now - lastTraffic))
        lastTraffic = now
        state.bytes &+= Int64(min(number("cache-speed"), 1.0e12) * elapsed)
        state.codec = string("video-format")
        state.hardware = string("hwdec-current")
        state.audioOutput = string("current-ao")
        state.dropped = Int(string("frame-drop-count") ?? "") ?? 0
        state.bitrate = Int(string("video-bitrate") ?? "")
        state.aid = Int32(string("aid") ?? "") ?? -1
        state.sid = Int32(string("sid") ?? "") ?? -1
        let count = min(512, Int(string("track-list/count") ?? "") ?? 0)
        if refreshTracks || state.audio.count + state.subtitles.count != count - 1 {
            refreshTracks = false
            state.audio.removeAll()
            state.subtitles.removeAll()
            for i in 0..<max(count, 0) {
                let key = "track-list/\(i)/"
                guard let kind = string(key + "type"), kind == "audio" || kind == "sub",
                      let id = Int32(string(key + "id") ?? "") else { continue }
                let title = [string(key + "lang"), string(key + "title"), string(key + "codec")]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                let track = Track(id: id, name: title.isEmpty ? "#\(id)" : title)
                if kind == "audio" { state.audio.append(track) } else { state.subtitles.append(track) }
            }
        }
    }

    public func snapshot() async -> Frame? {
        await withCheckedContinuation { result in
            queue.async { [self] in result.resume(returning: capture()) }
        }
    }

    private func capture() -> Frame? {
        guard let handle, state.ready, videoEnabled, !state.failed, !state.ended else { return nil }
        let args: [String] = ["screenshot-raw", "video"]
        let words = args.map { strdup($0) }
        defer { words.forEach { free($0) } }
        var argv = words.map { UnsafePointer<CChar>($0) } + [nil]
        var node = mpv_node()
        guard mpv_command_ret(handle, &argv, &node) >= 0 else { return nil }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list?.pointee else { return nil }
        var width = 0, height = 0, stride = 0
        var bytes: mpv_byte_array?
        for i in 0..<Int(list.num) {
            guard let key = list.keys[i] else { continue }
            let value = list.values[i]
            switch String(cString: key) {
            case "w": width = Int(value.u.int64)
            case "h": height = Int(value.u.int64)
            case "stride": stride = Int(value.u.int64)
            case "data" where value.format == MPV_FORMAT_BYTE_ARRAY: bytes = value.u.ba?.pointee
            default: break
            }
        }
        guard let bytes, let data = bytes.data, width > 0, height > 0, width <= 16384,
              stride >= width * 4, height <= bytes.size / stride else { return nil }
        return Frame(width: width, height: height, stride: stride, pixels: Data(bytes: data, count: height * stride))
    }
}

/// Measure consecutive, advancing audio timestamps while time-pos is unchanged.
/// A speed change can produce negative audio timestamps and a discontinuity.
struct AudioProgressGap {
    private var start = 0.0
    private var previous: (audio: Double, time: TimeInterval)?

    mutating func reset() { previous = nil }

    mutating func sample(audio: Double, at time: TimeInterval) -> Int {
        guard audio.isFinite, time.isFinite else { reset(); return 0 }
        defer { previous = (audio, time) }
        guard let previous, time > previous.time, time - previous.time <= 0.25,
              audio > previous.audio, audio - previous.audio <= (time - previous.time) * 5 + 0.05 else {
            start = time
            return 0
        }
        let elapsed = time - start
        return elapsed >= 0.3 ? Int((elapsed * 1_000).rounded()) : 0
    }
}
