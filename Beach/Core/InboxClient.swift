import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct InboxConfig: Sendable, Equatable {
    let address: String
    let token: String

    init(address: String, token: String) throws {
        self.address = try Self.normalizedAddress(address)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BeachError("请填写有效的临时导入服务口令。")
        }
        self.token = trimmed
    }

    static func normalizedAddress(_ input: String) throws -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = raw.contains("://") ? raw : "http://" + raw
        guard !raw.isEmpty, !address.contains("\\"), var parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 80), !parts.path.contains("\\"),
              !parts.path.contains("%"), !parts.path.split(separator: "/").contains("..") else {
            throw BeachError("请填写有效的临时导入服务地址。")
        }
        try Self.checkHost(host)
        parts.host = host
        parts.scheme = scheme
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let value = parts.url?.absoluteString else { throw BeachError("服务地址格式不正确。") }
        return value
    }

    fileprivate static func checkHost(_ host: String) throws {
        try Connection.checkHost(host)
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        let invalid = BeachError("该地址指向手机自身或无效。请使用 iPhone 能访问的服务器地址。")
        guard !name.isEmpty, !name.contains("%"), !name.utf8.contains(0) else { throw invalid }
        var ipv4 = in_addr()
        // inet_aton also handles abbreviated, octal and integer IPv4 literals.
        if inet_aton(name, &ipv4) == 1 {
            let address = UInt32(bigEndian: ipv4.s_addr)
            if address == 0 || address >> 24 == 127 { throw invalid }
        } else if name.contains(":") {
            var bytes = [UInt8](repeating: 0, count: 16)
            guard inet_pton(AF_INET6, name, &bytes) == 1 else { throw invalid }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }), bytes[15] <= 1 { throw invalid }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff,
               bytes[12] == 127 || bytes.suffix(4).allSatisfy({ $0 == 0 }) { throw invalid }
        }
    }
}

enum InboxIncomingAction: Equatable, Sendable {
    case importText(String)
    case playTask(String)
}

enum InboxImportLink {
    static func parseIncomingURL(_ url: URL) -> String? {
        guard case let .importText(link) = parseIncomingAction(url) else { return nil }
        return link
    }

    static func parseIncomingAction(_ url: URL) -> InboxIncomingAction? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "beach", let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        if host == "play" {
            let ids = parts.queryItems?.filter { $0.name == "id" } ?? []
            guard ids.count == 1, let id = ids[0].value,
                  id.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil else { return nil }
            return .playTask(id)
        }
        guard host == "import" else { return nil }
        // Shortcuts may append a literal magnet URL with its own &dn= and &tr= parameters.
        if let query = parts.percentEncodedQuery, let separator = query.firstIndex(of: "="),
           ["url", "text"].contains(String(query[..<separator])) {
            let value = query[query.index(after: separator)...]
            if value.lowercased().hasPrefix("magnet:?"), value.prefix(while: { $0 != "&" }).contains("=") {
                return extract(String(value)).map(InboxIncomingAction.importText)
            }
        }
        for item in parts.queryItems ?? [] where item.name == "url" || item.name == "text" {
            if let text = item.value, let link = extract(text) { return .importText(link) }
        }
        return nil
    }

    static func containsSupportedLink(_ text: String) -> Bool { link(in: text) != nil }

    static func link(in text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("beach://"), let url = URL(string: value) {
            return parseIncomingURL(url)
        }
        return extract(value)
    }

    private static func extract(_ text: String) -> String? {
        // An ED2K file can have extra fields before |/ and a separate sources list after it.
        let pattern = #"(?i)magnet:\?[^\s<>"'，。；、【】「」]+|ed2k://\|file\|[^|\r\n]+\|(?!0+\|)[0-9]{1,19}\|[a-f0-9]{32}\|"#
            + #"(?:(?!/\|)[^|\s]+\|)*+/(?:\|sources,[^|\s]+\|/)?(?=$|[\s<>"'，。；、【】「」.,;:!?)}\]）])"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        var link = String(text[range])
        while let last = link.last, ".,;:!?)]}）".contains(last) { link.removeLast() }
        return link
    }
}

struct InboxArtwork: Codable, Sendable {
    let poster: String?
    let fanart: String?
    let stills: [String]
}

struct InboxMetadata: Codable, Sendable {
    let title: String?
    let originalTitle: String?
    let code: String?
    let summary: String?
    let releaseDate: String?
    let year: String?
    let runtimeSeconds: Int?
    let rating: Double?
    let studio: String?
    let series: String?
    let actors: [String]
    let tags: [String]
    let artwork: InboxArtwork?

    enum CodingKeys: String, CodingKey {
        case title, code, summary, year, rating, studio, series, actors, tags, artwork
        case originalTitle = "original_title", releaseDate = "release_date", runtimeSeconds = "runtime_seconds"
    }

    private enum NFOKeys: String, CodingKey { case originaltitle }

    init(from decoder: Decoder) throws {
        // Before scraping, the service only sends the artwork object.
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        originalTitle = try fields.decodeIfPresent(String.self, forKey: .originalTitle)
            ?? decoder.container(keyedBy: NFOKeys.self).decodeIfPresent(String.self, forKey: .originaltitle)
        code = try fields.decodeIfPresent(String.self, forKey: .code)
        summary = try fields.decodeIfPresent(String.self, forKey: .summary)
        releaseDate = try fields.decodeIfPresent(String.self, forKey: .releaseDate)
        if let number = try? fields.decode(Int.self, forKey: .year) { year = String(number) }
        else { year = try fields.decodeIfPresent(String.self, forKey: .year) }
        runtimeSeconds = try fields.decodeIfPresent(Int.self, forKey: .runtimeSeconds)
        rating = try fields.decodeIfPresent(Double.self, forKey: .rating)
        studio = try fields.decodeIfPresent(String.self, forKey: .studio)
        series = try fields.decodeIfPresent(String.self, forKey: .series)
        actors = try fields.decodeIfPresent([String].self, forKey: .actors) ?? []
        tags = try fields.decodeIfPresent([String].self, forKey: .tags) ?? []
        artwork = try fields.decodeIfPresent(InboxArtwork.self, forKey: .artwork)
    }
}

struct InboxStream: Codable, Sendable {
    let url: URL
    let headers: [String: String]
    let filename: String
    let size: Int64

    var userAgent: String {
        headers.first { $0.key.lowercased() == "user-agent" }?.value ?? InboxClient.playbackUserAgent
    }

    func validate() throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 80), InboxClient.validUserAgent(userAgent) else {
            throw BeachError("服务器返回的播放地址或请求头无效。")
        }
        try InboxConfig.checkHost(host)
    }
}

struct InboxTask: Identifiable, Codable, Sendable {
    let id: String
    let linkKind: String
    let displayName: String
    let status: String
    let scrapeStatus: String
    let offlineProgress: Double
    let videoFilename: String
    let videoSize: Int64
    let errorMessage: String
    let scrapeError: String
    let createdAt: Double
    let updatedAt: Double
    let playable: Bool
    let canPromote: Bool
    let canDelete: Bool
    let metadata: InboxMetadata
    private let rawEmbyItemId: String?
    private let rawEmbyCode: String?
    private let rawEmbyTitle: String?
    var stream: InboxStream?

    enum CodingKeys: String, CodingKey {
        case id, status, playable, metadata, stream
        case linkKind = "link_kind", displayName = "display_name", scrapeStatus = "scrape_status"
        case offlineProgress = "offline_progress", videoFilename = "video_filename", videoSize = "video_size"
        case errorMessage = "error_message", scrapeError = "scrape_error"
        case createdAt = "created_at", updatedAt = "updated_at", canPromote = "can_promote", canDelete = "can_delete"
        case rawEmbyItemId = "emby_item_id", rawEmbyCode = "emby_code", rawEmbyTitle = "emby_title"
    }

    var embyItemId: String { rawEmbyItemId ?? "" }
    var embyCode: String { rawEmbyCode ?? "" }
    var embyTitle: String { rawEmbyTitle ?? "" }
    public var isInEmby: Bool { status == "in_emby" || !embyItemId.isEmpty }
    var isInLibrary: Bool { isInEmby || status == "promoted" }
    var canQuickPlay: Bool { playable || isInLibrary }
    var lookupCode: String {
        let code = embyCode.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? (metadata.code ?? "") : code
    }

    var title: String {
        [metadata.title, embyTitle, displayName, videoFilename, embyCode]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? id
    }

    var statusLabel: String {
        if status == "promoted" { return "已转入 Emby" }
        if isInEmby { return "已在 Emby" }
        switch status {
        case "queued": return "排队中"
        case "offlining": return "离线中 \(Int(offlineProgress))%"
        case "generating_strm": return "生成 STRM"
        case "promoting": return promotionFailed ? "转入失败" : "转入中"
        case "failed": return "失败"
        default:
            switch scrapeStatus {
            case "scraping": return "可播放·刮削中"
            case "failed": return "可播放·刮削失败"
            case "done": return "已刮削"
            default: return playable ? "可播放" : "处理中"
            }
        }
    }

    var importing: Bool { !isInEmby && ["queued", "offlining", "generating_strm"].contains(status) }
    var promotionFailed: Bool { !isInEmby && status == "promoting" && !errorMessage.isEmpty }
    var canRescrape: Bool { playable && scrapeStatus != "scraping" && scrapeStatus != "pending" }
    var needsRefresh: Bool {
        if isInLibrary { return false }
        if status == "promoting" { return !promotionFailed }
        return importing || scrapeStatus == "scraping" || (playable && scrapeStatus == "pending")
    }

    // Mirror the service's status groups when an older server ignores list parameters.
    func matches(filter: InboxFilter, query: String) -> Bool {
        guard status != "deleting" else { return false }
        let included: Bool
        switch filter {
        case .all: included = true
        case .pending: included = !isInEmby && (status == "playable" || status == "ready")
        case .importing: included = importing || (!isInEmby && status == "promoting" && !promotionFailed)
        case .imported: included = isInLibrary
        case .failed: included = !isInEmby && (status == "failed" || promotionFailed)
        }
        guard included else { return false }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return true }
        let fields = [displayName, videoFilename, embyCode, embyTitle, metadata.code, metadata.title,
                      metadata.originalTitle, metadata.summary, metadata.studio, metadata.series,
                      metadata.year, metadata.releaseDate].compactMap { $0 }
        return (fields + metadata.actors + metadata.tags).contains { $0.localizedCaseInsensitiveContains(term) }
    }

    public static func matchEmbyFilm(in films: [Film], itemId: String, code: String) -> Film? {
        if !itemId.isEmpty {
            for film in films {
                // BeachSource.id includes the media version. The Inbox sends the parent item ID.
                if let source = film.playbackSources.first(where: { $0.itemID == itemId }) {
                    if let selected = film.playbackSources.first(where: { $0.id == film.sourceKey && $0.itemID == itemId }) {
                        return film.selecting(selected)
                    }
                    return film.selecting(source)
                }
            }
        }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        if let match = films.first(where: {
            $0.code?.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(code) == .orderedSame
        }) { return match }
        return films.first { film in
            let title = film.title
            guard let prefix = title.range(of: code, options: [.anchored, .caseInsensitive]) else { return false }
            guard let next = title[prefix.upperBound...].first else { return true }
            return !next.isLetter && !next.isNumber
        }
    }
}

extension EmbyStore {
    func inboxFilm(itemId: String, code: String, home: [Film] = []) async throws -> Film? {
        if missingIndex { try? await hydrate() }
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        if !itemId.isEmpty {
            if itemGroups[itemId] == nil { try await resolveInboxItem(itemId) }
            guard !erased, !Task.isCancelled else { throw CancellationError() }
            // resolveInboxItem returns without registering an item only on HTTP 404.
            if let group = itemGroups[itemId] {
                guard let card = cards[group] else { return nil }
                return InboxTask.matchEmbyFilm(in: [card], itemId: itemId, code: "")
            }
        }
        guard !code.isEmpty else { return nil }
        return InboxTask.matchEmbyFilm(in: all, itemId: "", code: code)
            ?? InboxTask.matchEmbyFilm(in: home, itemId: "", code: code)
    }
}

enum InboxFilter: String, CaseIterable, Identifiable, Sendable {
    case all, pending, importing, imported, failed
    var id: Self { self }
    var label: String {
        switch self {
        case .all: "全部"
        case .pending: "待整理"
        case .importing: "进行中"
        case .imported: "已入库"
        case .failed: "失败"
        }
    }
}

enum InboxSort: String, CaseIterable, Identifiable, Sendable {
    case newest, largest
    var id: Self { self }
    var label: String { self == .newest ? "最新导入" : "体积最大" }
}

struct InboxListOptions: Equatable, Sendable {
    var filter: InboxFilter = .all
    var query = ""
    var sort: InboxSort = .newest

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filter == rhs.filter
            && lhs.sort == rhs.sort
            && lhs.query.unicodeScalars.elementsEqual(rhs.query.unicodeScalars)
    }

    static func validateTrimmedQuery(_ term: String) throws {
        guard term.unicodeScalars.count <= 120, !term.unicodeScalars.contains("\0") else {
            throw BeachError("搜索关键词不能超过 120 个字符且不能包含非法控制字符")
        }
    }
}

enum InboxTaskAction: Sendable {
    case promote, delete, rescrape

    func allows(_ task: InboxTask) -> Bool {
        switch self {
        case .promote: task.canPromote && !task.isInLibrary
        case .rescrape: task.canRescrape && !task.isInLibrary
        case .delete: task.canDelete && task.status != "promoting" && task.status != "promoted"
        }
    }

    func apply(id: String, client: InboxClient) async throws -> InboxTask? {
        switch self {
        case .promote: return try await client.promote(id: id)
        case .rescrape: return try await client.rescrape(id: id)
        case .delete:
            try await client.delete(id: id)
            return nil
        }
    }
}

struct InboxCounts: Codable, Sendable, Equatable {
    let total, pending, importing, imported, promoted, inEmby, failed: Int

    enum CodingKeys: String, CodingKey {
        case total, pending, importing, imported, promoted, failed
        case inEmby = "in_emby"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        total = try fields.decodeIfPresent(Int.self, forKey: .total) ?? 0
        pending = try fields.decodeIfPresent(Int.self, forKey: .pending) ?? 0
        importing = try fields.decodeIfPresent(Int.self, forKey: .importing) ?? 0
        imported = try fields.decodeIfPresent(Int.self, forKey: .imported) ?? 0
        promoted = try fields.decodeIfPresent(Int.self, forKey: .promoted) ?? 0
        inEmby = try fields.decodeIfPresent(Int.self, forKey: .inEmby) ?? 0
        failed = try fields.decodeIfPresent(Int.self, forKey: .failed) ?? 0
    }

    subscript(filter: InboxFilter) -> Int {
        switch filter {
        case .all: total
        case .pending: pending
        case .importing: importing
        case .imported: imported
        case .failed: failed
        }
    }
}

struct InboxCloudSpace: Codable, Sendable, Equatable {
    let totalBytes, usedBytes, freeBytes: Int64

    enum CodingKeys: String, CodingKey {
        case totalBytes = "total_bytes", usedBytes = "used_bytes", freeBytes = "free_bytes"
    }
}

struct InboxOfflineQuota: Codable, Sendable, Equatable {
    let total, used, left: Int
}

struct InboxStats: Codable, Sendable, Equatable {
    let counts: InboxCounts
    let tempCloudBytes, localCacheBytes: Int64
    let cloudSpace: InboxCloudSpace?
    let offlineQuota: InboxOfflineQuota?

    enum CodingKeys: String, CodingKey {
        case counts
        case tempCloudBytes = "temp_cloud_bytes", localCacheBytes = "local_cache_bytes"
        case cloudSpace = "cloud_space", offlineQuota = "offline_quota"
    }
}

enum InboxBytes {
    static func format(_ bytes: Int64, compact: Bool = false) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(max(0, bytes))
        var index = 0
        while value >= 1000 && index < units.count - 1 {
            value /= 1000
            index += 1
        }
        let number = String(format: value.rounded() == value ? "%.0f" : "%.1f", value)
        return number + (compact ? String(units[index].prefix(1)) : " " + units[index])
    }
}

struct InboxTaskList: Codable, Sendable {
    let items: [InboxTask]
    let total: Int
    public let stats: InboxStats?
}

struct InboxHealth: Codable, Sendable {
    let ok: Bool
    let service: String
    let version: String
}

struct InboxErrorResponse: Codable, Sendable {
    let error: String
}

protocol InboxTransport: Sendable {
    func data(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (Data, URLResponse)
}

extension URLSession: InboxTransport {}

private final class InboxNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class InboxClient: Sendable {
    static let playbackUserAgent = "Beach-iOS/1.1"
    private static let noRedirects = InboxNoRedirects()
    private static let shared: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: noRedirects, delegateQueue: nil)
    }()

    let id = UUID()
    private let config: InboxConfig
    private let session: InboxTransport

    init(config: InboxConfig, session: InboxTransport? = nil) {
        self.config = config
        self.session = session ?? Self.shared
    }

    func uses(_ configuration: InboxConfig) -> Bool { config == configuration }

    func health() async throws -> InboxHealth {
        try await json("/v1/health", authenticated: false)
    }

    func importLink(_ text: String, waitSeconds: Int = 12, resolveStream: Bool = true) async throws -> InboxTask {
        guard let link = InboxImportLink.link(in: text) else {
            throw BeachError("未找到磁力链接或 ed2k 链接。")
        }
        // Share text may contain unrelated private data. Send only the extracted link.
        let body = try JSONSerialization.data(withJSONObject: [
            "url": link, "text": "", "wait_seconds": waitSeconds, "resolve_stream": resolveStream
        ])
        let task: InboxTask = try await json("/v1/import", method: "POST", body: body,
                                             userAgent: resolveStream ? Self.playbackUserAgent : nil)
        try task.stream?.validate()
        return task
    }

    func tasks(limit: Int = 50, offset: Int = 0, filter: InboxFilter? = nil,
               query: String = "", sort: InboxSort? = nil) async throws -> InboxTaskList {
        var params = [URLQueryItem(name: "limit", value: String(limit)),
                      URLQueryItem(name: "offset", value: String(offset))]
        if let filter { params.append(URLQueryItem(name: "filter", value: filter.rawValue)) }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        try InboxListOptions.validateTrimmedQuery(term)
        if !term.isEmpty { params.append(URLQueryItem(name: "q", value: term)) }
        if let sort { params.append(URLQueryItem(name: "sort", value: sort.rawValue)) }
        var parts = URLComponents()
        parts.queryItems = params
        // The service's form decoder treats a literal + as a space.
        let encoded = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return try await json("/v1/tasks?" + encoded)
    }

    func stats() async throws -> InboxStats {
        try await json("/v1/stats")
    }

    // Refresh the loaded window, including earlier pages whose order may have changed.
    func history(limit: Int, options: InboxListOptions) async throws -> InboxTaskList {
        var rows: [InboxTask] = []
        var seen = Set<String>()
        var offset = 0
        var total = 0
        var stats: InboxStats?
        var local = false
        repeat {
            try Task.checkCancellation()
            let page = try await tasks(limit: local ? 200 : min(200, limit - offset), offset: offset,
                                       filter: options.filter, query: options.query, sort: options.sort)
            if offset == 0 {
                stats = page.stats
                // Legacy deployments omit stats and ignore all three options.
                local = stats == nil && options != InboxListOptions()
            }
            total = page.total
            let unique = page.items.filter { seen.insert($0.id).inserted }
            if unique.isEmpty { break }
            rows += unique
            offset += page.items.count
        } while offset < total && (local || offset < limit)

        if local {
            rows = rows.filter { $0.matches(filter: options.filter, query: options.query) }
            if options.sort == .largest { rows.sort { $0.videoSize > $1.videoSize } }
            total = rows.count
        }
        return InboxTaskList(items: Array(rows.prefix(limit)), total: total, stats: stats)
    }

    func task(id: String) async throws -> InboxTask {
        try await json(taskPath(id))
    }

    // GET of a newly promoted task asks the companion to backfill its Emby ID.
    func refreshingEmbyID(for original: InboxTask) async throws -> InboxTask {
        try Task.checkCancellation()
        guard original.status == "promoted", original.embyItemId.isEmpty else { return original }
        let refreshed = try? await task(id: original.id)
        try Task.checkCancellation()
        guard let refreshed, refreshed.id == original.id, refreshed.isInLibrary else { return original }
        return refreshed
    }

    func stream(id: String, userAgent: String = "Beach-iOS/1.1") async throws -> InboxStream {
        let stream: InboxStream = try await json(taskPath(id) + "/stream", userAgent: userAgent)
        try stream.validate()
        return stream
    }

    func artworkData(relativePath: String) async throws -> Data {
        let path = relativePath.hasPrefix("/") ? relativePath : "/" + relativePath
        let pattern = #"\A/v1/tasks/[a-zA-Z0-9_-]+/art/(poster|fanart|stills/[0-9]{1,3})\z"#
        guard path.range(of: pattern, options: .regularExpression) != nil else {
            throw BeachError("临时导入图片路径无效。")
        }
        return try await send(path)
    }

    func promote(id: String) async throws -> InboxTask {
        try await json(taskPath(id) + "/promote", method: "POST")
    }

    func rescrape(id: String) async throws -> InboxTask {
        try await json(taskPath(id) + "/rescrape", method: "POST")
    }

    func delete(id: String) async throws {
        struct Receipt: Decodable { let deleted: Bool; let id: String }
        let receipt: Receipt = try await json(taskPath(id), method: "DELETE")
        guard receipt.deleted, receipt.id == id else { throw BeachError("服务器未确认删除此任务。") }
    }

    private func taskPath(_ id: String) throws -> String {
        guard id.range(of: #"\A[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil else {
            throw BeachError("临时导入任务标识无效。")
        }
        return "/v1/tasks/" + id
    }

    fileprivate static func validUserAgent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && value.utf8.allSatisfy { (32...126).contains($0) }
    }

    private func json<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil,
                                    userAgent: String? = nil, authenticated: Bool = true) async throws -> T {
        let data = try await send(path, method: method, body: body, userAgent: userAgent, authenticated: authenticated)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send(_ path: String, method: String = "GET", body: Data? = nil,
                      userAgent: String? = nil, authenticated: Bool = true) async throws -> Data {
        guard let url = URL(string: config.address + path) else { throw BeachError("服务地址格式不正确。") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if authenticated { request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization") }
        if let userAgent {
            guard Self.validUserAgent(userAgent) else { throw BeachError("播放请求头无效。") }
            request.setValue(userAgent, forHTTPHeaderField: "X-Playback-User-Agent")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: Self.noRedirects)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            let message = try? JSONDecoder().decode(InboxErrorResponse.self, from: data).error
            if let message, !message.isEmpty, !message.contains(config.token), !message.contains("://") {
                throw BeachError(message, status: status)
            }
            throw BeachError("临时导入服务返回 HTTP \(status)。", status: status)
        }
        return data
    }
}
