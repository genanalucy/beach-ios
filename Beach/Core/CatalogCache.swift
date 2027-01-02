import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct CacheSection: Identifiable {
    enum Kind: Hashable { case home, recent, covers, index, video }
    struct Entry: Identifiable {
        let id: String
        let title: String
        var subtitle: String? = nil
        var bytes: Int64? = nil
    }
    let id: Kind
    let bytes: Int64
    let entries: [Entry]

    static func fileBytes(_ url: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        return Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}

// Each connection owns its directory. Only typed catalog rows and thumbnails
// enter the cache; the login, item response and playback URL never do.
actor CatalogCache {
    private let root: URL
    private let limit: Int
    private let files = FileManager.default
    private var snapshot: URL { root.appendingPathComponent("catalog.json") }
    private var homeFile: URL { root.appendingPathComponent("home.json") }
    private var covers: URL { root.appendingPathComponent("covers", isDirectory: true) }
    private var pending: [String: Task<Data?, Never>] = [:]
    private var generation = 0
    private var invalidated = false
    private var usage: Int?
    private var retained: Set<String>?
    private let detailLimit = 200
    #if canImport(UIKit)
    let decoded = NSCache<NSString, UIImage>()
    #endif

    init(namespace: String, directory: URL? = nil, imageLimit: Int = 128 * 1024 * 1024) {
        let parent = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let valid = !namespace.isEmpty && namespace.utf8.count <= 128 &&
            namespace.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        self.root = parent.appendingPathComponent("BeachCatalog", isDirectory: true)
            .appendingPathComponent(valid ? namespace : UUID().uuidString, isDirectory: true)
        self.limit = max(0, imageLimit)
        #if canImport(UIKit)
        decoded.totalCostLimit = 48 * 1024 * 1024
        #endif
    }

    func recent() -> [Film] {
        guard let data = try? Data(contentsOf: snapshot, options: .mappedIfSafe),
              let rows = try? JSONDecoder().decode([Film].self, from: data) else { return [] }
        return Array(rows.prefix(detailLimit))
    }

    private func write(_ films: [Film]) {
        guard !Task.isCancelled,
              let data = try? JSONEncoder().encode(Array(films.prefix(detailLimit))),
              !Task.isCancelled else { return }
        try? persist(data, at: snapshot)
    }

    func readHome() -> BeachHome? {
        guard let data = try? Data(contentsOf: homeFile) else { return nil }
        return try? JSONDecoder().decode(BeachHome.self, from: data)
    }

    func writeHome(_ home: BeachHome) {
        var safe = home
        safe.continuing = home.continuing.filter(\.canCache)
        safe.recent = home.recent.filter(\.canCache)
        safe.recommended = home.recommended.filter(\.canCache)
        guard !Task.isCancelled, let data = try? JSONEncoder().encode(safe) else { return }
        let previous = artworkKeys()
        try? persist(data, at: homeFile)
        prune(previous)
    }

    // A sync receipt may already have promoted a confirmed resume point on disk.
    func writeRecommendations(_ snapshot: BeachHome) {
        var current = readHome() ?? snapshot
        current.recommendationOrder = snapshot.recommendationOrder
        current.recommended = snapshot.recommended
        writeHome(current)
    }

    func detail(id: Int) -> Film? {
        var films = recent()
        guard let index = films.firstIndex(where: { $0.id == id }) else { return nil }
        if index != 0 {
            let item = films.remove(at: index)
            films.insert(item, at: 0)
            write(films)
        }
        return films[0]
    }

    func remember(_ film: Film) {
        guard film.canCache, !Task.isCancelled else { return }
        let previous = artworkKeys()
        var films = recent()
        films.removeAll { $0.id == film.id }
        films.insert(film, at: 0)
        write(films)
        prune(previous)
    }

    func forget(id: Int) {
        let previous = artworkKeys()
        write(recent().filter { $0.id != id })
        if var home = readHome() {
            home.continuing.removeAll { $0.id == id }
            home.recent.removeAll { $0.id == id }
            home.recommended.removeAll { $0.id == id }
            writeHome(home)
        }
        prune(previous)
    }

    func update(id: Int, state: FilmState, promote: Bool = true) {
        var details = recent()
        if let index = details.firstIndex(where: { $0.id == id }) {
            details[index].state = details[index].state.merging(state)
            write(details)
        }
        guard var home = readHome() else { return }
        let all = home.continuing + home.recent + home.recommended + details
        guard var film = all.first(where: { $0.id == id }) else { return }
        film.state = film.state.merging(state)
        if let index = home.recent.firstIndex(where: { $0.id == id }) { home.recent[index] = film }
        if let index = home.recommended.firstIndex(where: { $0.id == id }) { home.recommended[index] = film }
        home.updateContinuing(film, promote: promote)
        writeHome(home)
    }

    private func artworkKeys() -> Set<String> {
        if let retained { return retained }
        let home = readHome() ?? BeachHome()
        let films = recent() + home.continuing + home.recent + home.recommended
        let keys = Set(films.compactMap(\.artworkID)).union(films.compactMap(\.landscapeID))
        retained = keys
        return keys
    }

    private func prune(_ previous: Set<String>) {
        guard !invalidated else { return }
        retained = nil
        let current = artworkKeys()
        for key in previous.subtracting(current) {
            try? files.removeItem(at: covers.appendingPathComponent(key))
            usage = nil
            #if canImport(UIKit)
            decoded.removeObject(forKey: key as NSString)
            #endif
        }
        #if canImport(UIKit)
        // A thumbnail first seen in a live search becomes durable on opening its detail.
        for key in current.subtracting(previous) {
            if let image = decoded.object(forKey: key as NSString),
               let data = image.jpegData(compressionQuality: 0.85) { store(data, key: key) }
        }
        #endif
    }

    func cacheSections() throws -> [CacheSection] {
        let home = readHome() ?? BeachHome()
        let details = recent()
        let onHome = home.continuing + home.recent + home.recommended
        var titles: [String: String] = [:]
        for film in onHome + details {
            if let key = film.artworkID { titles[key] = film.title }
            if let key = film.landscapeID { titles[key] = film.title }
        }
        func entries(_ films: [Film]) -> [CacheSection.Entry] {
            var seen = Set<Int>()
            return films.compactMap { film in
                guard seen.insert(film.id).inserted else { return nil }
                return CacheSection.Entry(id: String(film.id), title: film.title)
            }
        }
        var images: [CacheSection.Entry] = []
        if files.fileExists(atPath: covers.path) {
            let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
            for url in try files.contentsOfDirectory(at: covers, includingPropertiesForKeys: Array(keys)) {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let key = url.lastPathComponent
                images.append(.init(id: key, title: titles[key] ?? "未关联海报", bytes: Int64(values.fileSize ?? 0)))
            }
        }
        images.sort { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        return [
            CacheSection(id: .home, bytes: try CacheSection.fileBytes(homeFile), entries: entries(onHome)),
            CacheSection(id: .recent, bytes: try CacheSection.fileBytes(snapshot), entries: entries(details)),
            CacheSection(id: .covers, bytes: images.reduce(0) { $0 + ($1.bytes ?? 0) }, entries: images)
        ]
    }

    private func discardImages() {
        generation += 1
        for task in pending.values { task.cancel() }
        pending.removeAll()
        #if canImport(UIKit)
        decoded.removeAllObjects()
        #endif
        usage = nil
    }

    func invalidate() {
        invalidated = true
        discardImages()
    }

    func clearCache(_ kind: CacheSection.Kind? = nil) throws {
        guard !invalidated else { throw CancellationError() }
        guard let kind else {
            discardImages()
            retained = nil
            if files.fileExists(atPath: root.path) { try files.removeItem(at: root) }
            return
        }
        switch kind {
        case .home, .recent:
            let file = kind == .home ? homeFile : snapshot
            let previous = artworkKeys()
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            prune(previous)
        case .covers:
            discardImages()
            if files.fileExists(atPath: covers.path) { try files.removeItem(at: covers) }
        case .index:
            throw BeachError("请在 Emby 账号下清除索引。")
        case .video:
            throw BeachError("请在视频缓存中清除视频分片。")
        }
    }

    func clear() {
        try? clearCache()
    }

    private func persist(_ data: Data, at url: URL) throws {
        guard !invalidated else { throw CancellationError() }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    func image(_ film: Film, landscape: Bool = false, load: @escaping () async -> Data?) async -> Data? {
        guard !invalidated, let key = landscape ? film.landscapeID : film.artworkID, !Task.isCancelled else { return nil }
        let path = covers.appendingPathComponent(key)
        if let data = try? Data(contentsOf: path), !data.isEmpty {
            try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return data
        }
        if let task = pending[key] { return await task.value }
        let version = generation
        let task = Task { await load() }
        pending[key] = task
        let result = await task.value
        guard generation == version else { return nil }
        pending[key] = nil
        guard let result, !result.isEmpty else { return nil }
        if artworkKeys().contains(key) { store(result, key: key) }
        return result
    }

    private func store(_ result: Data, key: String) {
        guard result.count <= limit, (try? persist(result, at: covers.appendingPathComponent(key))) != nil else { return }
        if let usage { self.usage = usage + result.count }
        if usage == nil || (usage ?? 0) > limit { trim(keeping: key) }
    }

    // Scan once after launching and again only when full. Leave room for
    // subsequent writes rather than re-enumerating the directory per poster.
    private func trim(keeping key: String) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? files.contentsOfDirectory(at: covers, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(url: URL, date: Date, size: Int)] = []
        var bytes = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { continue }
            entries.append((url, values.contentModificationDate ?? .distantPast, size))
            bytes += size
        }
        if bytes > limit {
            for item in entries.sorted(by: { $0.date < $1.date }) where item.url.lastPathComponent != key {
                if bytes <= limit - limit / 8 { break }
                if (try? files.removeItem(at: item.url)) != nil { bytes -= item.size }
            }
        }
        usage = bytes
    }
}

extension BeachHome {
    mutating func updateContinuing(_ film: Film, promote: Bool) {
        let index = continuing.firstIndex { $0.id == film.id }
        continuing.removeAll { $0.id == film.id }
        guard film.state.resume != nil else { return }
        continuing.insert(film, at: promote ? 0 : index ?? continuing.count)
        continuing = Array(continuing.prefix(20))
    }
}

extension Film {
    fileprivate var canCache: Bool {
        let strings = [name, catalogTitle, originalTitle, location, coverKey, code, studio, releaseDate,
                       coverVersion, landscapeVersion, series]
        return strings.compactMap { $0 }.allSatisfy(Self.safeText) &&
               tags.allSatisfy(Self.safeText) && performers.allSatisfy(Self.safeText)
    }

    private static func safeText(_ value: String) -> Bool {
        let normalized = value.lowercased()
        return !normalized.contains("://") && !normalized.contains("?token=") && !normalized.contains("?sign=") &&
            !normalized.contains("?ticket=") && !normalized.contains("?sig=")
    }

    var landscapeID: String? {
        guard canCache else { return nil }
        let source = selectedSource?.itemID ?? coverKey ?? ""
        let version = landscapeVersion ?? coverVersion ?? ""
        return "\(id)-landscape-\(beachID(source + "\u{0}" + version))"
    }

    var artworkID: String? {
        guard canCache else { return nil }
        if let coverKey, !coverKey.isEmpty {
            let key = Data((coverKey + "\u{0}" + (coverVersion ?? "")).utf8)
                .base64EncodedString().replacingOccurrences(of: "/", with: "_")
            return key.count <= 210 ? "\(id)-\(key)" : nil
        }
        if hasLocalPoster == true { return "\(id)-poster" }
        if hasThumb == true { return "\(id)-thumb" }
        return nil
    }
}
