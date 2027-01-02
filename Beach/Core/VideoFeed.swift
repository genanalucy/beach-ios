import Foundation

struct VideoSnapshot: Equatable {
    var ranges: [Range<Double>] = []
    var downloaded: Int64 = 0

    func contains(position: Double, duration: Double) -> Bool {
        guard duration.isFinite, duration > 0, position.isFinite else { return false }
        let fraction = min(position / duration, 1.0.nextDown)
        return ranges.contains { $0.contains(fraction) }
    }

    func ahead(position: Double, duration: Double) -> Double {
        guard duration > 0, let range = ranges.first(where: { $0.contains(position / duration) }) else { return 0 }
        return max(0, range.upperBound * duration - position)
    }
}

/// VLC, the thumbnail generator and sequential prefetch share a single request
/// per block. A seek can move the window without filling the gap it skipped.
actor VideoFeed {
    // A cancelled reader must be able to leave even when another reader
    // still needs the transfer. All completions run on the feed actor.
    private final class Transfer {
        var task: Task<Void, Never>?
        var result: Result<Data, Error>?
        var waiters: [UUID: CheckedContinuation<Data, Error>] = [:]

        func cancel() { task?.cancel() }

        func remove(_ reader: UUID) {
            waiters.removeValue(forKey: reader)?.resume(throwing: CancellationError())
        }
    }

    private final class PendingBlock {
        struct Retry {
            var transfer: Transfer?
            var readers = Set<UUID>()
        }

        let initial: Transfer
        var readers = Set<UUID>()
        var retries: [Bool: Retry] = [:]

        init(_ initial: Transfer) { self.initial = initial }
    }

    let total: Int64
    let mime: String
    let key: String
    private let namespace: String
    private let title: String
    private let version: VideoFileVersion
    private let disk: VideoDisk?
    private let filmID: Int?
    private var confirmed: Bool
    private var staging: [Int64: Data] = [:]
    private let http: VideoHTTP
    private var firstBlock: Data?
    private var closed = false
    private var persist = true
    private var pending: [Int64: PendingBlock] = [:]
    private var aheadTask: Task<Void, Never>?
    private var aheadOffset: Int64?
    private var window: Range<Int64> = 0..<0
    private var wifiOnly = false
    private var retryAfter = Date.distantPast

    init(http: VideoHTTP, probe: VideoReply, namespace: String, source: String,
         title: String, disk: VideoDisk? = .shared, filmID: Int? = nil) throws {
        let bytes = probe.data
        let type = probe.mime.lowercased()
        guard probe.total > 0, !bytes.isEmpty, VideoReply.allowsMedia(type), !bytes.starts(with: "#EXTM3U".utf8)
        else { throw URLError(.unsupportedURL) }
        if bytes.dropFirst(4).starts(with: "ftyp".utf8) { mime = "video/mp4" }
        else if bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { mime = "video/x-matroska" }
        else { mime = type }
        total = probe.total
        // A server can reuse a validator even when the probe bytes have changed.
        version = VideoFileVersion(total: probe.total, validator: probe.validator, prefix: bytes)
        // A rotated token should reuse data. A replacement file should not.
        key = beachDigest([source, String(probe.total), probe.validator, bytes.base64EncodedString()].joined(separator: "\n"))
        self.title = title
        self.namespace = namespace
        self.disk = disk
        self.filmID = filmID
        confirmed = filmID == nil
        self.http = http
    }

    func confirmPlayback() async {
        guard let disk, !closed, !confirmed else { return }
        confirmed = true
        defer { staging.removeAll() }
        for offset in staging.keys.sorted() {
            guard persist, !closed, !Task.isCancelled, let data = staging[offset] else { break }
            await disk.write(data, namespace: namespace, key: key, title: title, offset: offset,
                             total: total, filmID: filmID)
        }
    }

    func stop() {
        closed = true
        staging.removeAll()
        firstBlock = nil
        aheadTask?.cancel()
        for block in pending.values {
            block.initial.cancel()
            for retry in block.retries.values { retry.transfer?.cancel() }
        }
        http.cancel()
    }

    func invalidateMismatchedPrefix() async {
        // A stopped login may already have been replaced under the same key.
        guard !closed, !Task.isCancelled else { return }
        // An index fetched before the header may belong to the replacement.
        stop()
        try? await disk?.remove(namespace: namespace, key: key)
    }

    // The loopback streams one block at a time, including partial first/last blocks.
    func readRange(_ range: Range<Int64>, wifiOnly: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let base = range.lowerBound / VideoDisk.chunkSize * VideoDisk.chunkSize
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= total,
              range.upperBound - base <= VideoDisk.chunkSize else { throw URLError(.badURL) }
        let size = min(VideoDisk.chunkSize, total - base)
        if range.count == size { return try await read(base, wifiOnly: wifiOnly) }
        if let disk, pending[base] == nil, staging[base] == nil,
           let part = await disk.readSlice(namespace: namespace, key: key, offset: base, range: range, version: version) {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            return part
        }
        // Keep misses and in-flight reads on the shared, version-checked transfer.
        let bytes = try await read(base, wifiOnly: wifiOnly)
        guard bytes.count == size else { throw URLError(.cannotDecodeRawData) }
        let start = bytes.startIndex + Int(range.lowerBound - base)
        return bytes[start..<(start + range.count)]
    }

    func read(_ offset: Int64, speculative: Bool = false, wifiOnly: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard !closed, offset >= 0, offset < total, offset % VideoDisk.chunkSize == 0 else {
            throw URLError(.cancelled)
        }
        if offset == 0, let firstBlock { return firstBlock }
        if let data = staging[offset] { return data }
        let existing = pending[offset]
        let block = existing ?? PendingBlock(start(offset, wifiOnly: wifiOnly, speculative: speculative))
        pending[offset] = block
        let reader = UUID()
        block.readers.insert(reader)
        // Register before suspending so even a fast retry is shared by all
        // waiters for this failed request, independently per network policy.
        let canRetry = existing != nil && !speculative
        if canRetry { block.retries[wifiOnly, default: .init()].readers.insert(reader) }
        defer { leave(reader, offset: offset, wifiOnly: wifiOnly) }
        return try await withTaskCancellationHandler {
            let bytes: Data
            do { bytes = try await wait(for: block.initial, reader: reader) }
            catch {
                try Task.checkCancellation()
                // Changing network policy cannot refresh a denied signed URL.
                // Once all readers leave, a new read can try independently.
                guard canRetry, !closed, !(error is VideoHTTP.AccessDenied) else { throw error }
                let retry = block.retries[wifiOnly]?.transfer ?? start(offset, wifiOnly: wifiOnly)
                block.retries[wifiOnly]?.transfer = retry
                bytes = try await wait(for: retry, reader: reader)
            }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            return bytes
        } onCancel: {
            Task { await self.leave(reader, offset: offset, wifiOnly: wifiOnly) }
        }
    }

    #if BEACH_SESSION_TESTS
    func readerCount(at offset: Int64) -> Int { pending[offset]?.readers.count ?? 0 }
    #endif

    private func start(_ offset: Int64, wifiOnly: Bool, speculative: Bool = false) -> Transfer {
        let transfer = Transfer()
        transfer.task = Task(priority: speculative ? .utility : .userInitiated) {
            let result: Result<Data, Error>
            do { result = .success(try await self.load(offset, wifiOnly: wifiOnly, speculative: speculative)) }
            catch { result = .failure(error) }
            transfer.result = result
            for waiter in transfer.waiters.values { waiter.resume(with: result) }
            transfer.waiters.removeAll()
        }
        return transfer
    }

    private func wait(for transfer: Transfer, reader: UUID) async throws -> Data {
        try Task.checkCancellation()
        if let result = transfer.result { return try result.get() }
        return try await withCheckedThrowingContinuation { transfer.waiters[reader] = $0 }
    }

    private func leave(_ reader: UUID, offset: Int64, wifiOnly: Bool) {
        guard let block = pending[offset], block.readers.remove(reader) != nil else { return }
        block.initial.remove(reader)
        block.retries[wifiOnly]?.transfer?.remove(reader)
        if block.retries[wifiOnly]?.readers.remove(reader) != nil,
           block.retries[wifiOnly]?.readers.isEmpty == true {
            block.retries.removeValue(forKey: wifiOnly)?.transfer?.cancel()
        }
        if block.readers.isEmpty {
            pending[offset] = nil
            block.initial.cancel()
        }
    }

    private func load(_ offset: Int64, wifiOnly: Bool, speculative: Bool = false) async throws -> Data {
        // Older clients could have stored a replacement file under the original probe's key.
        let size = min(VideoDisk.chunkSize, total - offset)
        if let data = await disk?.read(namespace: namespace, key: key, offset: offset, version: version),
           Int64(data.count) == size { return data }
        try Task.checkCancellation()
        let reply: VideoReply
        do {
            reply = try await http.get(offset: offset, length: VideoDisk.chunkSize, wifiOnly: wifiOnly,
                                       version: version)
        } catch is VideoFileVersion.PrefixMismatch {
            await invalidateMismatchedPrefix()
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        guard !closed, reply.total == total, reply.validator == version.validator,
              Int64(reply.data.count) == size else {
            throw URLError(.badServerResponse)
        }
        // VLC returns to the start after reading a trailing MP4 index.
        guard let disk else {
            if offset == 0 { firstBlock = reply.data }
            return reply.data
        }
        if !confirmed {
            // A failed launch or a detail preview must not evict the last played film.
            // Keep the header plus two recent blocks for VLC's initial index seeks.
            if staging.count >= 3, let victim = staging.keys.filter({ $0 != 0 }).min() {
                staging[victim] = nil
            }
            staging[offset] = reply.data
        } else if persist {
            let saved = await disk.write(reply.data, namespace: namespace, key: key, title: title,
                                         offset: offset, total: total, playbackWindow: window,
                                         speculative: speculative, filmID: filmID)
            // Storage pressure can clear mid-playback. Back off speculative
            // reads, but keep trying to save blocks actually needed by VLC.
            if !saved && !Task.isCancelled { retryAfter = Date().addingTimeInterval(10) }
        }
        return reply.data
    }

    static func readWindow(position: Double, duration: Double, total: Int64, limit: Int64) -> Range<Int64> {
        guard duration.isFinite, duration > 0, position.isFinite, position >= 0, position < duration,
              total > 0, limit > 0 else { return 0..<0 }
        let chunk = VideoDisk.chunkSize
        let cursor = Int64(min(Double(total - 1), position / duration * Double(total), Double(Int64.max / 2)))
        let end = cursor + min(total - cursor, limit)
        let stop = end == total ? end : end / chunk * chunk
        return (cursor / chunk * chunk)..<stop
    }

    func sample(position: Double, duration: Double, limit: Int64, wifiOnly: Bool,
                save: Bool = true) async -> VideoSnapshot {
        guard let disk else { return VideoSnapshot(downloaded: http.downloaded) }
        persist = save
        let next = Self.readWindow(position: position, duration: duration, total: total, limit: limit)
        let movedBack = next.lowerBound < window.lowerBound
        let outside = aheadOffset.map { !next.contains($0) } ?? (next != window)
        let policyChanged = self.wifiOnly != wifiOnly
        window = next
        self.wifiOnly = wifiOnly
        if let task = aheadTask, policyChanged || outside || !save {
            task.cancel()
            // A player can still need the partial block after prefetch stops.
            // Only a network policy change forces it to retry under its own rules.
            if policyChanged, let offset = aheadOffset { pending[offset]?.initial.cancel() }
            await task.value
        }
        let ranges = await disk.ranges(namespace: namespace, key: key)
        // A rewind can leave the old request within the new window but
        // ahead of an uncached gap. Keep it only if playback can reach it.
        if movedBack, next == window, let task = aheadTask {
            let start = next.lowerBound
            let firstGap = ranges.first(where: { $0.contains(start) })?.upperBound ?? start
            if aheadOffset.map({ $0 > firstGap }) ?? true {
                task.cancel()
                await task.value
            }
        }
        if next == window, aheadTask == nil, confirmed, !closed, persist, Date() >= retryAfter, !window.isEmpty {
            aheadTask = Task(priority: .utility) { await self.prefetch(ranges) }
        }
        let length = Double(total)
        return VideoSnapshot(ranges: ranges.map {
            (Double($0.lowerBound) / length)..<(Double($0.upperBound) / length)
        }, downloaded: http.downloaded)
    }

    private func prefetch(_ cached: [Range<Int64>]) async {
        defer { aheadTask = nil }
        guard let disk else { return }
        var cursor = window.lowerBound
        while !closed, persist, Date() >= retryAfter, !Task.isCancelled, window.contains(cursor) {
            if let part = cached.first(where: { $0.contains(cursor) }) {
                cursor = part.upperBound
                continue
            }
            // Demand reads always have priority over background work.
            guard pending.isEmpty else { return }
            guard await disk.canPrefetch(namespace: namespace, key: key, window: window,
                                         size: min(VideoDisk.chunkSize, total - cursor)) else { return }
            // A demand read can take priority while free space is checked.
            guard !closed, pending.isEmpty, window.contains(cursor), !Task.isCancelled else { return }
            aheadOffset = cursor
            defer { aheadOffset = nil }
            do {
                let bytes = try await read(cursor, speculative: true, wifiOnly: wifiOnly)
                cursor += Int64(bytes.count)
            } catch {
                if !Task.isCancelled { retryAfter = Date().addingTimeInterval(5) }
                return
            }
        }
    }
}
