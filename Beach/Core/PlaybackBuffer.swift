import Foundation

/// VLCKit 3 reports input and demux counters, not a loaded time range.
/// Use a short window so container overhead and startup probes don't accumulate.
struct PlaybackBuffer {
    private var input: Int32?
    private var demux: Int32?
    private var lastTime: Double = 0
    private var samples: [(time: Double, read: Double, consumed: Double)] = []
    private var byteRate: Double = 0
    private var target: Double = 0
    private var decodedEnd: Double = 0
    private(set) var end: Double = 0

    mutating func reset(at seconds: Double, cacheMS: Int, bitrate: Int?,
                        input: Int32 = 0, demux: Int32 = 0) {
        self = PlaybackBuffer()
        self.input = input
        self.demux = demux
        lastTime = seconds
        target = Double(max(0, cacheMS)) / 1000
        if let bitrate, bitrate > 0 { byteRate = Double(bitrate) / 8 }
    }

    mutating func sample(input: Int32, demux: Int32, position: Double, duration: Double) {
        guard duration.isFinite, position.isFinite, position >= 0, duration > 0 else { return }
        let received = input &- (self.input ?? input)
        let used = demux &- (self.demux ?? demux)
        defer {
            self.input = input
            self.demux = demux
            lastTime = position
        }
        guard received >= 0, used >= 0, position >= lastTime, position - lastTime < 8 else {
            samples.removeAll()
            decodedEnd = 0
            end = 0
            return
        }
        if samples.last?.time == lastTime {
            samples[samples.count - 1].read += Double(received)
            samples[samples.count - 1].consumed += Double(used)
        } else {
            samples.append((lastTime, Double(received), Double(used)))
        }
        samples.removeAll { position - $0.time > 6 }
        let elapsed = position - (samples.first?.time ?? position)
        let consumed = samples.reduce(0) { $0 + $1.consumed }
        if elapsed >= 1, consumed > 0, used > 0 {
            let measured = consumed / elapsed
            byteRate = byteRate == 0 ? measured : 0.75 * byteRate + 0.25 * measured
        }
        guard byteRate > 0, target > 0, received > 0 || used > 0 else { return }
        // Demuxed data feeds the playback queue. Bytes still ahead of the demuxer
        // are a separate input buffer. Both are bounded estimates, never file totals.
        let queued = min(target, max(0, decodedEnd - position) + Double(used) / byteRate)
        decodedEnd = position + queued
        let ahead = max(0, samples.reduce(0) { $0 + $1.read } - consumed)
        end = min(duration, decodedEnd + min(6, ahead / byteRate))
    }
}
