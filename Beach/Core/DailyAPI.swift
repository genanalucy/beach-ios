import Foundation

struct FilmState: Codable, Equatable {
    struct Versions: Codable, Equatable {
        var favorite = 0
        var rating = 0
        var later = 0
        var progress = 0
        var reason = 0
        var feedback = 0
    }

    var favorite = false
    var rating = 0
    var later = false
    var position: Double = 0
    var duration: Double = 0
    var versions = Versions()
    var likeReason = ""
    var feedback = ""
    var playSeconds: Double = 0
    var leaveRatio: Double = 0
    // Only the live queue can vouch for a pending sample. Never cache this marker.
    var pendingPlayback: UUID?
    enum CodingKeys: String, CodingKey {
        case favorite, rating, later, position, duration, versions, likeReason, feedback, playSeconds, leaveRatio
    }
    var realRatio: Double { duration > 0 ? playSeconds / duration : 0 }
    var resume: ResumeStore.Entry? { ResumeStore.entry(position, duration, false) }

    func merging(_ newer: FilmState) -> FilmState {
        var result = self
        if newer.versions.favorite >= versions.favorite {
            result.favorite = newer.favorite
            result.versions.favorite = newer.versions.favorite
        }
        if newer.versions.rating >= versions.rating {
            result.rating = newer.rating
            result.versions.rating = newer.versions.rating
        }
        if newer.versions.reason >= versions.reason {
            result.likeReason = newer.likeReason
            result.versions.reason = newer.versions.reason
        }
        if newer.versions.feedback >= versions.feedback {
            result.feedback = newer.feedback
            result.versions.feedback = newer.versions.feedback
        }
        if newer.versions.later >= versions.later {
            result.later = newer.later
            result.versions.later = newer.versions.later
        }
        if newer.versions.progress >= versions.progress {
            result.position = newer.position
            result.duration = newer.duration
            result.leaveRatio = newer.leaveRatio
            result.playSeconds = newer.playSeconds
            result.pendingPlayback = newer.pendingPlayback
            result.versions.progress = newer.versions.progress
        }
        return result
    }
}

// The previous beta cached titles without feedback and watch-time fields.
extension FilmState.Versions {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorite = try c.decode(Int.self, forKey: .favorite)
        rating = try c.decode(Int.self, forKey: .rating)
        later = try c.decode(Int.self, forKey: .later)
        progress = try c.decode(Int.self, forKey: .progress)
        reason = try c.decodeIfPresent(Int.self, forKey: .reason) ?? 0
        feedback = try c.decodeIfPresent(Int.self, forKey: .feedback) ?? 0
    }
}

extension FilmState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorite = try c.decode(Bool.self, forKey: .favorite)
        rating = try c.decode(Int.self, forKey: .rating)
        later = try c.decode(Bool.self, forKey: .later)
        position = try c.decode(Double.self, forKey: .position)
        duration = try c.decode(Double.self, forKey: .duration)
        versions = try c.decode(Versions.self, forKey: .versions)
        likeReason = try c.decodeIfPresent(String.self, forKey: .likeReason) ?? ""
        feedback = try c.decodeIfPresent(String.self, forKey: .feedback) ?? ""
        playSeconds = try c.decodeIfPresent(Double.self, forKey: .playSeconds) ?? 0
        leaveRatio = try c.decodeIfPresent(Double.self, forKey: .leaveRatio) ?? (duration > 0 ? position / duration : 0)
    }
}

struct RecommendationOrder: Codable, Hashable {
    var seed = 0
    var exclude = Set<Int>()

    func shuffled(excluding previous: Set<Int>) -> Self {
        let next = (seed + Int.random(in: 1..<1_000_000) - 1) % 1_000_000 + 1
        return Self(seed: next, exclude: previous)
    }
}

struct BeachHome: Codable, Equatable {
    var continuing: [Film] = []
    var recent: [Film] = []
    var recommended: [Film] = []
    // Older caches and the unseeded server Home response have no order metadata.
    var recommendationOrder: RecommendationOrder?
    var recommendationSeed: Int? { recommendationOrder?.seed }

    enum CodingKeys: String, CodingKey {
        case continuing = "continueWatching", recent, recommended, recommendationOrder
    }
}

extension Array where Element == Film {
    func demoting(_ previous: Set<Int>) -> [Film] {
        guard !previous.isEmpty else { return self }
        return filter { !previous.contains($0.id) } + filter { previous.contains($0.id) }
    }
}

struct BeachPlaylist: Identifiable, Codable, Equatable {
    var id = 0
    var name: String
    var assetIDs: [Int] = []
    var version = 0

    enum CodingKeys: String, CodingKey {
        case id, name, assetIDs = "assetIds", version
    }
}

struct BeachFacets: Codable {
    let actors: [String]
    let studios: [String]
    let tags: [String]
    let series: [String]
    let hasMore: Bool
}

struct BeachFollow: Codable, Hashable {
    let kind: String
    let name: String
}

struct BeachFollowing: Codable {
    let items: [BeachFollow]
    let recent: [Film]
}

struct BeachDownload: Identifiable, Decodable {
    let id: Int
    let assetID: Int?
    let status: String

    enum CodingKeys: String, CodingKey {
        case id, assetID = "assetId", status
    }
}

struct HistoryItem: Codable, Identifiable {
    var film: Film
    let lastPlayed: Double?
    var completed: Bool
    let playCount: Int
    var id: Int { film.id }
}

struct HistoryPage: Codable {
    let items: [HistoryItem]
    let hasMore: Bool
}

struct PersonalSummary: Codable {
    let history, unfinished, completed, favorite, later, rated, playlists, following, downloads: Int
}

struct FilmExtras: Codable {
    let director: String?
    let summary: String?
    let stills: Int
    let hasLandscape: Bool
    let releaseDate: String?
    let duration: Double?
    let rating: Double?
}

struct FilmReply: Codable {
    let conflict: Bool
    let state: FilmState
    let previousVersions: FilmState.Versions?
}

struct PlaylistReply: Codable {
    let conflict: Bool
    let item: BeachPlaylist?
}

extension Peach {
    private func daily<Response: Decodable>(_ route: String, _ params: [String: String] = [:],
                                             body: Data? = nil) async throws -> Response {
        let data = try await data("/api/beach/" + route, params, body: body)
        let decoder = JSONDecoder()
        if emby == nil { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        return try decoder.decode(Response.self, from: data)
    }

    private func send<Response: Decodable>(_ route: String, _ request: some Encodable) async throws -> Response {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try await daily(route, body: encoder.encode(request))
    }

    func home(order: RecommendationOrder = RecommendationOrder(seed: Int.random(in: 1...1_000_000)),
              preserving ids: [Int] = [], serverBatch: [Film]? = nil) async throws -> BeachHome {
        var params = emby == nil ? [:] : ["seed": String(order.seed),
                                          "exclude": order.exclude.sorted().map(String.init).joined(separator: ",")]
        if emby != nil, !ids.isEmpty { params["preserve"] = ids.map(String.init).joined(separator: ",") }
        var result: BeachHome = try await daily("home", params)
        if emby == nil {
            // Legacy Home is unseeded. Keep it usable if the separate endpoint is unavailable.
            do {
                if let serverBatch {
                    result.recommended = serverBatch
                } else {
                    let page = try await recommendations(hidden: false, seed: order.seed, offset: 0, exclude: order.exclude)
                    result.recommended = page.items
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                result.recommendationOrder = nil
                return result
            }
        }
        result.recommendationOrder = order
        return result
    }

    func extras(id: Int) async throws -> FilmExtras {
        try await daily("detail-extras", ["id": String(id)])
    }

    func detailImage(id: Int, index: Int) async throws -> Data {
        try await data("/api/beach/detail-image", ["id": String(id), "index": String(index)])
    }

    func related(id: Int) async throws -> [Film] {
        struct Reply: Decodable { let items: [Film] }
        let reply: Reply = try await daily("related", ["id": String(id)])
        return reply.items
    }

    func personal() async throws -> PersonalSummary { try await daily("personal") }

    func history(search: String, scope: String, offset: Int, minimumCount: Int = 0) async throws -> HistoryPage {
        var rows: [HistoryItem] = []
        // Some servers cap the requested page size. Keep the loaded range on refresh.
        repeat {
            try Task.checkCancellation()
            let page: HistoryPage = try await daily("history", [
                "q": search, "scope": scope, "offset": String(offset + rows.count),
                "limit": String(min(200, max(40, minimumCount - rows.count)))
            ])
            rows += page.items
            if page.items.isEmpty || !page.hasMore { return HistoryPage(items: rows, hasMore: false) }
        } while rows.count < minimumCount
        return HistoryPage(items: rows, hasMore: true)
    }

    func recommendations(hidden: Bool, seed: Int, offset: Int, exclude: Set<Int> = [],
                         preserving ids: [Int] = []) async throws -> LibraryPage {
        var params = ["scope": hidden ? "hidden" : "all", "seed": String(seed),
                      "offset": String(offset), "limit": "20"]
        if emby != nil, !hidden, !ids.isEmpty { params["preserve"] = ids.map(String.init).joined(separator: ",") }
        if !hidden && !exclude.isEmpty {
            if emby != nil {
                params["exclude"] = exclude.sorted().map(String.init).joined(separator: ",")
            } else if offset < 40 {
                // Reorder the same two pages locally on older servers. Later pages
                // retain their original offsets even when the previous batch reappears.
                params["offset"] = "0"
                params["limit"] = String(max(40, offset + 20))
                let page: LibraryPage = try await daily("recommendations", params)
                let first = Array(page.items.prefix(40)).demoting(exclude)
                let items = first + page.items.dropFirst(40)
                return LibraryPage(items: Array(items.dropFirst(offset).prefix(20)),
                                   hasMore: page.hasMore || items.count > offset + 20)
            }
        }
        return try await daily("recommendations", params)
    }

    func setHidden(_ hidden: Bool, id: Int) async throws {
        struct Request: Encodable { let id: Int; let hidden: Bool }
        struct Reply: Decodable { let id: Int; let hidden: Bool }
        let reply: Reply = try await send("recommendations", Request(id: id, hidden: hidden))
        guard reply.id == id, reply.hidden == hidden else { throw BeachError("推荐偏好未保存。") }
    }

    func browse(search: String = "", actor: String = "", studio: String = "", tag: String = "",
                series: String = "", scope: String = "all", playlistID: Int? = nil,
                offset: Int = 0, limit: Int = 60, sort: String = "recent") async throws -> LibraryPage {
        var params = [
            "q": search, "actor": actor, "studio": studio, "tag": tag, "series": series,
            "scope": scope, "offset": String(max(0, offset)),
            "limit": String(min(200, max(1, limit))), "sort": sort
        ]
        if let playlistID { params["playlist_id"] = String(playlistID) }
        return try await daily("library", params)
    }

    func detail(id: Int) async throws -> Film {
        let film: Film = try await daily("item", ["id": String(id)])
        guard film.id == id else { throw BeachError("服务器返回的影片编号不一致。") }
        return film
    }

    func facets(search: String = "", offset: Int = 0, limit: Int = 100) async throws -> BeachFacets {
        try await daily("facets", [
            "q": search, "offset": String(max(0, offset)), "limit": String(min(200, max(1, limit)))
        ])
    }

    func following() async throws -> BeachFollowing { try await daily("following") }

    func follow(kind: String, name: String, following: Bool) async throws {
        struct Request: Encodable { let kind: String; let name: String; let following: Bool }
        struct Reply: Decodable { let ok: Bool }
        let reply: Reply = try await send("follow", Request(kind: kind, name: name, following: following))
        guard reply.ok else { throw BeachError("未能更新关注。") }
    }

    func tags(id: Int, tags: [String]) async throws -> Film {
        struct Request: Encodable { let id: Int; let tags: [String] }
        let film: Film = try await send("tags", Request(id: id, tags: tags))
        guard film.id == id else { throw BeachError("服务器返回的影片编号不一致。") }
        return film
    }

    func correct(id: Int, code: String? = nil, title: String? = nil) async throws -> Film {
        struct Request: Encodable { let id: Int; let code: String?; let title: String? }
        let film: Film = try await send("correct", Request(id: id, code: code, title: title))
        guard film.id == id else { throw BeachError("服务器返回的影片编号不一致。") }
        return film
    }

    func download(id: Int, url: String) async throws -> BeachDownload {
        struct Request: Encodable { let id: Int; let url: String }
        return try await send("download", Request(id: id, url: url))
    }

    func downloads() async throws -> [BeachDownload] {
        struct Reply: Decodable { let items: [BeachDownload] }
        let reply: Reply = try await daily("downloads")
        return reply.items
    }

    func playlists() async throws -> [BeachPlaylist] {
        struct Reply: Decodable { let items: [BeachPlaylist] }
        let reply: Reply = try await daily("playlists")
        return reply.items
    }

    func sync(id: Int, edit: DailyEdit, version: Int) async throws -> FilmReply {
        struct Request: Encodable {
            let id: Int
            let field: String
            let version: Int
            var favorite: Bool?
            var rating: Int?
            var later: Bool?
            var position: Double?
            var duration: Double?
            var sessionId: String?
            var reason: String?
            var feedback: String?
            var watched: Double?
            var seeks: Int?
        }
        var request = Request(id: id, field: edit.field, version: version)
        switch edit {
        case .favorite(let value): request.favorite = value
        case .rating(let value): request.rating = value
        case .later(let value): request.later = value
        case .reason(let value): request.reason = value
        case .feedback(let value): request.feedback = value
        case .progress(let position, let duration, let session, let watched, let seeks):
            request.position = position
            request.duration = duration
            request.sessionId = session?.uuidString
            request.watched = watched
            request.seeks = seeks
        case .history(let complete):
            struct HistoryChange: Encodable { let id: Int; let version: Int; let action: String }
            return try await send("history", HistoryChange(id: id, version: version,
                action: complete ? "complete" : "clear"))
        }
        return try await send("sync", request)
    }

    func sync(playlist: BeachPlaylist, delete: Bool, clientID: UUID) async throws -> PlaylistReply {
        struct Request: Encodable {
            let id: Int?
            let name: String
            let assetIds: [Int]
            let version: Int
            let delete: Bool
            let clientId: String?
        }
        return try await send("playlist", Request(id: playlist.id > 0 ? playlist.id : nil,
            name: playlist.name, assetIds: playlist.assetIDs, version: playlist.version,
            delete: delete, clientId: playlist.id < 0 ? clientID.uuidString : nil))
    }
}
