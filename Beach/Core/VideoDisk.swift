import Foundation

/// Only complete, aligned byte ranges are reusable. Cache keys are stable
/// opaque IDs supplied by the player, never transport URLs or HTTP headers.
actor VideoDisk {
    static let shared = VideoDisk()
    static let chunkSize: Int64 = 2 * 1024 * 1024
    static let capacity: Int64 = 8 * 1024 * 1024 * 1024
    static let reserve: Int64 = 1024 * 1024 * 1024

    private struct Source: Hashable {
        let namespace: String
        let key: String
        var valid: Bool { VideoDisk.validID(namespace) && VideoDisk.validID(key) }
    }

    private struct Metadata: Codable {
        let title: String
        let total: Int64
        var filmID: Int?

        func length(at offset: Int64) -> Int64 {
            guard offset >= 0, offset < total, offset % VideoDisk.chunkSize == 0 else { return 0 }
            return min(total - offset, VideoDisk.chunkSize)
        }
    }

    private final class Movie {
        var info: Metadata
        var parts: [Int64: Date] = [:]
        var modified: Date?
        var verifiedPrefix: Data?
        var bytes: Int64 { parts.keys.reduce(0) { $0 + info.length(at: $1) } }

        init(_ info: Metadata) { self.info = info }
    }

    private let files = FileManager.default
    private let root: URL
    private let limit: Int64
    private let minimumFree: Int64
    private let available: (URL) -> Int64?
    private var movies: [Source: Movie] = [:]
    private var selectedFilms: [String: Int] = [:]
    private var loaded = false
    private var used: Int64 = 0

    init(directory: URL? = nil, limit: Int64 = VideoDisk.capacity, minimumFree: Int64 = VideoDisk.reserve,
         available: @escaping (URL) -> Int64? = { url in
             let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
             return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
         }) {
        let parent = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        root = parent.appendingPathComponent("BeachVideo", isDirectory: true)
        self.limit = max(0, limit)
        self.minimumFree = max(0, minimumFree)
        self.available = available
    }

    // Only a frame actually presented by the player may replace the previous movie.
    func didDisplay(namespace: String, filmID: Int, key: String?) throws {
        guard Self.validID(namespace), key.map(Self.validID) ?? true else { throw BeachError("视频缓存标识无效。") }
        try Task.checkCancellation()
        selectedFilms[namespace] = filmID
        try load()
        for (id, movie) in movies where id.namespace == namespace && movie.info.filmID != filmID {
            if id.key == key {
                // An older install may already have the exact same validated source.
                var info = movie.info
                info.filmID = filmID
                try persist(JSONEncoder().encode(info), to: folder(id).appendingPathComponent("info.json"))
                movie.info = info
            } else {
                try remove(namespace: namespace, key: id.key)
            }
        }
    }

    func read(namespace: String, key: String, offset: Int64, version: VideoFileVersion? = nil) -> Data? {
        readSlice(namespace: namespace, key: key, offset: offset, range: nil, version: version)
    }

    // The range uses absolute media offsets and must fit in one complete block.
    func readSlice(namespace: String, key: String, offset: Int64, range: Range<Int64>?,
                   version: VideoFileVersion? = nil) -> Data? {
        let id = Source(namespace: namespace, key: key)
        guard id.valid, !Task.isCancelled, (try? load()) != nil,
              let movie = movies[id], let touched = movie.parts[offset] else { return nil }
        let size = movie.info.length(at: offset)
        let block = offset..<(offset + size)
        let span = range ?? block
        guard !span.isEmpty, span.lowerBound >= offset, span.upperBound <= block.upperBound else { return nil }
        if let version {
            guard version.total == movie.info.total else {
                try? remove(namespace: namespace, key: key)
                return nil
            }
            // Even a slice in block zero can skip a conflicting byte in the probe.
            if (offset != 0 || span != block), movie.verifiedPrefix != version.prefix, movie.parts[0] != nil {
                let head = folder(id).appendingPathComponent("0")
                if validFile(head, size: movie.info.length(at: 0)) {
                    guard let file = try? FileHandle(forReadingFrom: head) else { return nil }
                    defer { try? file.close() }
                    guard let prefix = try? file.read(upToCount: version.prefix.count),
                          prefix.count == version.prefix.count else { return nil }
                    guard prefix == version.prefix else {
                        try? remove(namespace: namespace, key: key)
                        return nil
                    }
                    movie.verifiedPrefix = version.prefix
                } else {
                    // The OS may have reclaimed only this block since the last scan.
                    try? evict(id, offset: 0)
                }
            }
        }
        let url = folder(id).appendingPathComponent(String(offset))
        guard validFile(url, size: size), let data = try? readFile(url, span: span, block: block),
              data.count == span.count else {
            try? evict(id, offset: offset)
            return nil
        }
        if offset == 0, span == block, let version {
            guard version.matches(data, at: 0) else {
                try? remove(namespace: namespace, key: key)
                return nil
            }
            movie.verifiedPrefix = version.prefix
        }
        let now = Date()
        if now.timeIntervalSince(touched) >= 60 {
            movie.parts[offset] = now
            try? files.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
        return data
    }

    private func readFile(_ url: URL, span: Range<Int64>, block: Range<Int64>) throws -> Data? {
        if span == block { return try Data(contentsOf: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(span.lowerBound - block.lowerBound))
        return try file.read(upToCount: span.count)
    }

    // Speculative downloads must leave room for playback and shouldn't
    // evict their own earlier blocks on a nearly full phone.
    func canPrefetch() -> Bool {
        guard (try? load()) != nil, limit >= Self.chunkSize,
              (try? files.createDirectory(at: root, withIntermediateDirectories: true)) != nil,
              let free = available(root), free > minimumFree else { return false }
        return free - minimumFree >= 2 * Self.chunkSize
    }

    // Preserve the playable prefix. Sparse blocks past a gap can still make
    // room when seeking backwards on a device with little free space.
    private func protectedPrefix(_ id: Source, window: Range<Int64>) -> Range<Int64> {
        let start = window.lowerBound
        var end = start
        if let movie = movies[id] {
            while end < window.upperBound, movie.parts[end] != nil {
                end += movie.info.length(at: end)
            }
        }
        return start..<end
    }

    // Check before downloading so we don't re-fetch parts we just evicted.
    func canPrefetch(namespace: String, key: String, window: Range<Int64>, size: Int64) -> Bool {
        let id = Source(namespace: namespace, key: key)
        guard id.valid, size > 0, size <= Self.chunkSize, size <= limit else { return false }
        let required = size + Self.chunkSize
        guard (try? load()) != nil,
              (try? files.createDirectory(at: root, withIntermediateDirectories: true)) != nil,
              let free = available(root), free >= 0, minimumFree <= Int64.max - required else { return false }
        let reclaim = max(used - (limit - size), minimumFree + required - free)
        guard reclaim > 0 else { return true }
        let current = protectedPrefix(id, window: window)
        return used - (current.upperBound - current.lowerBound) >= reclaim
    }

    @discardableResult
    func write(_ data: Data, namespace: String, key: String, title: String, offset: Int64, total: Int64,
               playbackWindow: Range<Int64>? = nil, speculative: Bool = false, filmID: Int? = nil) -> Bool {
        if let filmID, selectedFilms[namespace] != filmID { return false }
        let id = Source(namespace: namespace, key: key)
        let info = Metadata(title: Self.safeTitle(title), total: total, filmID: filmID)
        let size = Int64(data.count)
        guard id.valid, !Task.isCancelled, size > 0, size <= limit, info.length(at: offset) == size else { return false }
        do {
            try load()
            if let existing = movies[id], existing.info.total != total {
                try remove(namespace: namespace, key: key)
            }
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let replacing = movies[id]?.parts[offset] != nil
            guard try makeSpace(for: size, replacing: replacing, id: id, offset: offset,
                                playbackWindow: playbackWindow, speculative: speculative),
                  !Task.isCancelled else { return false }
            let dir = folder(id)
            let metadata = dir.appendingPathComponent("info.json")
            if movies[id] == nil || !files.fileExists(atPath: metadata.path) {
                try files.createDirectory(at: dir, withIntermediateDirectories: true)
                try persist(JSONEncoder().encode(info), to: metadata)
            }
            try persist(data, to: dir.appendingPathComponent(String(offset)))
            let movie = movies[id] ?? Movie(info)
            if offset == 0 { movie.verifiedPrefix = nil }
            if movie.parts.updateValue(Date(), forKey: offset) == nil { used += size }
            movie.modified = modified(dir)
            movies[id] = movie
            return true
        } catch {
            loaded = false
            return false
        }
    }

    func ranges(namespace: String, key: String) -> [Range<Int64>] {
        let id = Source(namespace: namespace, key: key)
        guard id.valid, (try? load()) != nil, let movie = movies[id] else { return [] }
        // iOS can reclaim Caches while the app is suspended. Re-scan a
        // changed folder once, without stat'ing thousands of files per tick.
        if movie.modified == nil || modified(folder(id)) != movie.modified {
            guard (try? refresh(id)) != nil else { return [] }
        }
        guard let current = movies[id] else { return [] }
        var result: [Range<Int64>] = []
        for start in current.parts.keys.sorted() {
            let end = start + current.info.length(at: start)
            if let last = result.last, last.upperBound == start {
                result[result.count - 1] = last.lowerBound..<end
            } else {
                result.append(start..<end)
            }
        }
        return result
    }

    func section(namespace: String) throws -> CacheSection {
        guard Self.validID(namespace) else { throw BeachError("视频缓存账号无效。") }
        try load(force: true)
        var entries: [CacheSection.Entry] = []
        for (id, movie) in movies where id.namespace == namespace {
            let bytes = movie.bytes
            let percent = (Double(bytes) / Double(movie.info.total)).formatted(.percent.precision(.fractionLength(0...1)))
            entries.append(.init(id: id.key, title: movie.info.title, subtitle: "已缓存 \(percent)", bytes: bytes))
        }
        entries.sort { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        return CacheSection(id: .video, bytes: entries.reduce(0) { $0 + ($1.bytes ?? 0) }, entries: entries)
    }

    func clear(namespace: String) throws {
        guard Self.validID(namespace) else { throw BeachError("视频缓存账号无效。") }
        selectedFilms[namespace] = nil
        let url = root.appendingPathComponent(namespace, isDirectory: true)
        if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
        for id in movies.keys.filter({ $0.namespace == namespace }) { forget(id) }
    }

    func remove(namespace: String, key: String) throws {
        let id = Source(namespace: namespace, key: key)
        guard id.valid else { throw BeachError("视频缓存标识无效。") }
        let dir = folder(id)
        if files.fileExists(atPath: dir.path) { try files.removeItem(at: dir) }
        forget(id)
    }

    private func folder(_ id: Source) -> URL {
        root.appendingPathComponent(id.namespace, isDirectory: true).appendingPathComponent(id.key, isDirectory: true)
    }

    private static func validID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 128 &&
        text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func safeTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1024,
              !trimmed.contains("://"), !trimmed.contains("="), !trimmed.contains("//"),
              !trimmed.lowercased().contains("%3d"), !trimmed.lowercased().contains("%2f") else { return "未命名影片" }
        return trimmed
    }

    private func persist(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func modified(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func validFile(_ url: URL, size: Int64) -> Bool {
        guard size > 0, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && values.fileSize == Int(size)
    }

    private func folders(_ parent: URL) throws -> [URL] {
        guard files.fileExists(atPath: parent.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        return try files.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys)).filter {
            guard Self.validID($0.lastPathComponent), let values = try? $0.resourceValues(forKeys: keys) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
    }

    private func load(force: Bool = false) throws {
        guard !loaded || force else { return }
        loaded = false
        movies.removeAll()
        used = 0
        for account in try folders(root) {
            for dir in try folders(account) {
                try refresh(Source(namespace: account.lastPathComponent, key: dir.lastPathComponent))
            }
        }
        loaded = true
    }

    private func refresh(_ id: Source) throws {
        forget(id)
        let dir = folder(id)
        let metadata = dir.appendingPathComponent("info.json")
        guard let data = try? Data(contentsOf: metadata), let info = try? JSONDecoder().decode(Metadata.self, from: data),
              info.total > 0 else {
            if files.fileExists(atPath: dir.path) { try files.removeItem(at: dir) }
            return
        }
        let movie = Movie(info)
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        for url in try files.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) where url.lastPathComponent != "info.json" {
            guard let offset = Int64(url.lastPathComponent), String(offset) == url.lastPathComponent,
                  validFile(url, size: info.length(at: offset)) else {
                try files.removeItem(at: url)
                continue
            }
            movie.parts[offset] = modified(url) ?? .distantPast
        }
        if movie.parts.isEmpty {
            try files.removeItem(at: dir)
        } else {
            movie.modified = modified(dir)
            movies[id] = movie
            used += movie.bytes
        }
    }

    private func forget(_ id: Source) {
        if let old = movies.removeValue(forKey: id) { used -= old.bytes }
    }

    private func evict(_ id: Source, offset: Int64) throws {
        guard let movie = movies[id], movie.parts[offset] != nil else { return }
        if movie.parts.count == 1 {
            try remove(namespace: id.namespace, key: id.key)
        } else {
            let dir = folder(id)
            let url = dir.appendingPathComponent(String(offset))
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            movie.parts[offset] = nil
            used -= movie.info.length(at: offset)
            movie.modified = modified(dir)
        }
    }

    private func makeSpace(for size: Int64, replacing: Bool, id: Source, offset: Int64,
                           playbackWindow: Range<Int64>?, speculative: Bool) throws -> Bool {
        let growth = replacing ? 0 : size
        let required = size + (speculative ? Self.chunkSize : 0)
        guard let free = available(root), free >= 0, minimumFree <= Int64.max - required else { return false }
        let shortage = max(0, minimumFree + required - free)
        let excess = max(0, used - (limit - growth))
        guard shortage > 0 || excess > 0 else { return true }
        let before = used
        let current = playbackWindow.map { protectedPrefix(id, window: $0) }
        let protectedBytes = current.map { $0.upperBound - $0.lowerBound } ?? 0
        guard used - protectedBytes >= max(shortage, excess) else { return false }
        // Evict a small batch to avoid sorting the full index for each chunk
        // while a long-running stream is at the disk limit.
        let target = max(shortage, excess, min(64 * 1024 * 1024, limit / 128))
        var candidates: [(id: Source, offset: Int64, date: Date, played: Bool)] = []
        for (source, movie) in movies {
            for (part, date) in movie.parts where id != source || part != offset {
                let active = source == id ? current : nil
                if active?.contains(part) == true { continue }
                candidates.append((source, part, date, part < (active?.lowerBound ?? 0)))
            }
        }
        // Reclaim the furthest played chunks first, even after a recent replay.
        candidates.sort {
            if $0.played != $1.played { return $0.played }
            return $0.played ? $0.offset < $1.offset : $0.date < $1.date
        }
        for part in candidates {
            guard !Task.isCancelled else { return false }
            try evict(part.id, offset: part.offset)
            if before - used >= target { break }
        }
        return used <= limit - growth && (shortage == 0 || (available(root) ?? 0) >= minimumFree + required)
    }
}
