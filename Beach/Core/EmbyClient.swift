import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct EmbyAccount: Codable, Equatable {
    let address: String
    let token: String
    let serverID: String
    let userID: String
    let username: String
    let deviceID: String
}

struct EmbyLibrary: Identifiable, Codable, Equatable {
    let id: String
    let name: String
}

struct EmbyEntity: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var imageTag: String?
}

struct EmbyUserData: Codable, Equatable {
    var favorite = false
    var played = false
    var position: Double = 0
    var playCount = 0
    // Preserve the numeric cache format, but distinguish omitted counts from explicit zeroes.
    var playCountMissing: Bool?
    var lastPlayed: String?
    // Local receipt only. A server timestamp alone can be a preview.
    var confirmedZero: Bool?
}

struct EmbySource: Identifiable, Codable, Equatable {
    var id: String
    var name: String?
    var path: String?
    var container: String?
    var protocolName: String?
    var width: Int?
    var height: Int?
    var bitrate: Int?
    var duration: Double?
    var isRemote = false
    var itemID: String?
    var requiresHeaders = false
}

struct EmbyMovie: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var originalTitle: String?
    var overview: String?
    var path: String?
    var series: String?
    var releaseDate: String?
    var created: String?
    var imageTag: String?
    var year: Int?
    var width: Int?
    var height: Int?
    var duration: Double?
    var providerIDs: [String: String] = [:]
    var actors: [EmbyEntity] = []
    var studios: [EmbyEntity] = []
    var tags: [String] = []
    var genres: [String] = []
    var sources: [EmbySource] = []
    var user = EmbyUserData()
    var backdropTags: [String] = []
    var director: String?
    var rating: Double?
    var presentationKey: String?
    var hasSubtitles = false
    var size: Int64?
}

enum EmbyReport: String {
    case start = "Playing"
    case progress = "Playing/Progress"
    case stop = "Playing/Stopped"
}

struct EmbyPlayback {
    let sources: [EmbySource]
    let sessionID: String
}

private typealias EmbyJSON = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    // Some servers send numeric item IDs and strings in place of booleans.
    func string(_ key: String) -> String? {
        guard let value = self[key] else { return nil }
        let s = value as? String ?? (value as? NSNumber)?.stringValue
        return s?.isEmpty == false ? s : nil
    }

    func optionalFlag(_ key: String) -> Bool? {
        switch string(key)?.lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }

    func flag(_ key: String) -> Bool { optionalFlag(key) == true }

    func int(_ key: String) -> Int? { string(key).flatMap(Int.init) }
    func seconds(_ key: String) -> Double? {
        guard let ticks = string(key).flatMap(Double.init), ticks >= 0, ticks.isFinite else { return nil }
        return ticks / 10_000_000
    }

    func object(_ key: String) -> EmbyJSON { self[key] as? EmbyJSON ?? [:] }
    func rows(_ key: String) -> [EmbyJSON] { self[key] as? [EmbyJSON] ?? [] }

    func names(_ key: String) -> [String] {
        (self[key] as? [String] ?? rows(key).compactMap { $0.string("Name") }).filter { !$0.isEmpty }
    }
}

private extension EmbyUserData {
    init(_ row: EmbyJSON, favorite: Bool) {
        self.favorite = favorite
        played = row.flag("Played")
        position = row.seconds("PlaybackPositionTicks") ?? 0
        if let count = row.int("PlayCount") { playCount = count }
        else { playCountMissing = true }
        lastPlayed = row.string("LastPlayedDate")
    }
}

private extension EmbyEntity {
    init?(_ row: EmbyJSON) {
        guard let label = row.string("Name") else { return nil }
        id = row.string("Id") ?? ""
        name = label
        imageTag = row.string("PrimaryImageTag") ?? row.object("ImageTags").string("Primary")
    }
}

private extension EmbySource {
    init?(_ row: EmbyJSON, retainRemoteURL: Bool) {
        guard let source = row.string("Id") else { return nil }
        id = source
        name = row.string("Name")
        itemID = row.string("ItemId")
        protocolName = row.string("Protocol")
        container = row.string("Container")
        let raw = row.string("Path")
        isRemote = row.flag("IsRemote") || raw?.contains("://") == true
        path = retainRemoteURL || raw?.contains("://") != true ? raw : nil
        requiresHeaders = !row.object("RequiredHttpHeaders").isEmpty
        duration = row.seconds("RunTimeTicks")
        bitrate = row.int("Bitrate")
        let video = row.rows("MediaStreams").first { $0.string("Type")?.lowercased() == "video" }
        width = row.int("Width") ?? video?.int("Width")
        height = row.int("Height") ?? video?.int("Height")
    }
}

private extension EmbyMovie {
    init?(_ row: EmbyJSON, favorite: Bool) {
        guard let key = row.string("Id"), let title = row.string("Name") else { return nil }
        id = key
        name = title
        originalTitle = row.string("OriginalTitle")
        overview = row.string("Overview")
        // Signed play URLs are temporary. Never include them in the index.
        if let value = row.string("Path"), !value.contains("://") { path = value }
        series = row.string("SeriesName")
        releaseDate = row.string("PremiereDate").map { String($0.prefix(10)) }
        created = row.string("DateCreated")
        imageTag = row.object("ImageTags").string("Primary") ?? row.string("PrimaryImageTag")
        backdropTags = row.names("BackdropImageTags")
        year = row.int("ProductionYear")
        let providers = row.object("ProviderIds")
        for name in providers.keys { providerIDs[name] = providers.string(name) }
        let people = row.rows("People")
        actors = people.filter { ["actor", "gueststar"].contains($0.string("Type")?.lowercased() ?? "actor") }
            .compactMap(EmbyEntity.init)
        director = people.first { $0.string("Type")?.lowercased() == "director" }?.string("Name")
        studios = row.rows("Studios").compactMap(EmbyEntity.init)
        tags = row.names("Tags")
        if tags.isEmpty { tags = row.names("TagItems") }
        genres = row.names("Genres")
        if genres.isEmpty { genres = row.names("GenreItems") }
        sources = row.rows("MediaSources").compactMap { EmbySource($0, retainRemoteURL: false) }
        width = row.int("Width") ?? sources.first?.width
        height = row.int("Height") ?? sources.first?.height
        duration = row.seconds("RunTimeTicks") ?? sources.first?.duration
        user = EmbyUserData(row.object("UserData"), favorite: favorite)
        rating = row.string("CommunityRating").flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
        presentationKey = row.string("PresentationUniqueKey")
        size = (row.string("Size") ?? row.rows("MediaSources").first?.string("Size")).flatMap(Int64.init)
        hasSubtitles = row.rows("MediaStreams").contains { $0.string("Type") == "Subtitle" } ||
            row.rows("MediaSources").contains { source in
                source.rows("MediaStreams").contains { $0.string("Type") == "Subtitle" }
            }
    }
}

private final class EmbyNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct EmbyClient {
    let account: EmbyAccount
    private let session: URLSession
    private static let shared: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: EmbyNoRedirects(), delegateQueue: nil)
    }()

    init(account: EmbyAccount, session: URLSession? = nil) {
        self.account = account
        self.session = session ?? Self.shared
    }

    static func normalizedAddress(_ input: String) throws -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = raw.contains("://") ? raw : "http://" + raw
        guard var parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, !host.contains("%"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 80), !address.contains("\\"),
              !parts.path.split(separator: "/").contains("..") else {
            throw BeachError("请填写 Emby 地址和端口。")
        }
        try Connection.checkHost(host)
        guard scheme != "http" || RedirectTarget.isLocal(host) else {
            throw BeachError("公网 Emby 地址请使用 HTTPS。")
        }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/emby") { path.removeLast(5) }
        parts.path = path
        parts.host = host
        parts.scheme = scheme
        guard let value = parts.url?.absoluteString else { throw BeachError("Emby 地址格式不正确。") }
        return value
    }

    private static func safeID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private func url(_ path: String, _ params: [String: String] = [:]) throws -> URL {
        guard let base = URLComponents(string: try Self.normalizedAddress(account.address)),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ Self.safeID(String($0)) })
        else { throw BeachError("Emby 项目标识无效。") }
        var parts = base
        parts.path = base.path + "/emby/" + path
        if !params.isEmpty {
            parts.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let result = parts.url else { throw BeachError("Emby 请求地址无效。") }
        return result
    }

    private func send(_ path: String, params: [String: String] = [:], method: String = "GET",
                      body: EmbyJSON? = nil, timeout: TimeInterval = 25) async throws -> Data {
        guard Self.safeID(account.deviceID), account.token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BeachError("Emby 连接信息无效，请重新登录。")
        }
        let target = try url(path, params)
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        let auth = "MediaBrowser Client=\"Beach\", Device=\"iPhone\", DeviceId=\"\(account.deviceID)\", Version=\"\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")\""
        request.setValue(auth, forHTTPHeaderField: "X-Emby-Authorization")
        if !account.token.isEmpty { request.setValue(account.token, forHTTPHeaderField: "X-Emby-Token") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            DiagnosticLog.shared.record(.error, module: .emby, message: "request failed path=/emby/\(path)")
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200...299: return data
        default:
            DiagnosticLog.shared.record(.error, module: .emby, message: "request failed path=/emby/\(path)")
            switch status {
            case 300...399: throw BeachError("请填写 Emby 最终地址，已拒绝带凭据跳转。", status: status)
            case 401: throw BeachError(account.token.isEmpty ? "Emby 账号或密码错误。" : "Emby 登录已失效，请重新登录。", status: status)
            case 403: throw BeachError("当前 Emby 账号没有访问权限。", status: status)
            case 404: throw BeachError("Emby 未找到对应的资源。", status: status)
            default: throw BeachError("Emby 请求失败（HTTP \(status)）。", status: status)
            }
        }
    }

    private func json(_ path: String, params: [String: String] = [:], body: EmbyJSON? = nil,
                      timeout: TimeInterval = 25) async throws -> EmbyJSON {
        let data = try await send(path, params: params, method: body == nil ? "GET" : "POST", body: body, timeout: timeout)
        guard let value = try JSONSerialization.jsonObject(with: data) as? EmbyJSON else {
            throw BeachError("Emby 返回了无法识别的数据。")
        }
        return value
    }

    static func login(address: String, username: String, password: String, deviceID: String,
                      session: URLSession? = nil) async throws -> EmbyAccount {
        let base = try normalizedAddress(address)
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw BeachError("请填写 Emby 用户名。") }
        let client = EmbyClient(account: EmbyAccount(address: base, token: "", serverID: "", userID: "",
                                                      username: name, deviceID: deviceID), session: session)
        let reply = try await client.json("Users/AuthenticateByName", body: ["Username": name, "Pw": password])
        let user = reply.object("User")
        guard let token = reply.string("AccessToken"), let id = user.string("Id"), Self.safeID(id),
              let server = reply.string("ServerId") ?? user.string("ServerId"), Self.safeID(server)
        else { throw BeachError("Emby 未返回有效的登录信息。") }
        return EmbyAccount(address: base, token: token, serverID: server, userID: id,
                           username: user.string("Name") ?? name, deviceID: deviceID)
    }

    func logout() async throws {
        _ = try await send("Sessions/Logout", method: "POST")
    }

    func libraries() async throws -> [EmbyLibrary] {
        let data = try await json("Users/\(account.userID)/Views", params: ["IncludeExternalContent":"false"])
        guard let items = data["Items"] as? [EmbyJSON] else { throw BeachError("Emby 未返回媒体库列表。") }
        return items.compactMap { row in
            let kind = row.string("CollectionType")?.lowercased() ?? ""
            guard ["movies", "mixed", "homevideos", ""].contains(kind),
                  let key = row.string("Id"), let name = row.string("Name") else { return nil }
            return EmbyLibrary(id: key, name: name)
        }
    }

    enum IndexChange: String {
        case metadata = "MinDateLastSaved"
        case user = "MinDateLastSavedForUser"
    }

    // Presence belongs to this response, never to a cached movie or queued edit.
    struct MovieRead {
        let movie: EmbyMovie
        let hasFavorite: Bool

        fileprivate init?(_ row: EmbyJSON) {
            let favorite = row.object("UserData").optionalFlag("IsFavorite")
            guard let movie = EmbyMovie(row, favorite: favorite ?? false) else { return nil }
            self.movie = movie
            hasFavorite = favorite != nil
        }
    }

    func movies(libraryID: String, offset: Int, limit: Int,
                change: IndexChange? = nil, since: Date? = nil) async throws -> (items: [MovieRead], total: Int) {
        guard !libraryID.isEmpty, offset >= 0, limit > 0 else { throw BeachError("请选择一个 Emby 媒体库。") }
        var params = [
            "ParentId":libraryID, "Recursive":"true", "IncludeItemTypes":"Movie",
            "StartIndex":String(offset), "Limit":String(limit), "SortBy":"SortName", "SortOrder":"Ascending",
            "EnableImages":"true", "EnableUserData":"true", "EnableTotalRecordCount":"true",
            "Fields":"DateCreated,PremiereDate,ProductionYear,Genres,OriginalTitle,Path,People,ProviderIds,Studios,Tags,MediaSources"
        ]
        if let change, let since { params[change.rawValue] = ISO8601DateFormatter().string(from: since) }
        let data = try await json("Users/\(account.userID)/Items", params: params)
        guard let rows = data["Items"] as? [EmbyJSON] else { throw BeachError("Emby 未返回影片列表。") }
        let movies = rows.compactMap(MovieRead.init)
        guard rows.count == movies.count else { throw BeachError("Emby 影片列表缺少编号或片名。") }
        return (movies, data.int("TotalRecordCount") ?? offset + rows.count + (rows.count == limit ? 1 : 0))
    }

    func movie(id: String) async throws -> (movie: EmbyMovie, hasFavorite: Bool, explicitZero: Bool) {
        let data = try await json("Users/\(account.userID)/Items/\(id)")
        guard let record = MovieRead(data), record.movie.id == id else { throw BeachError("Emby 返回的影片编号不一致。") }
        return (record.movie, record.hasFavorite, data.object("UserData").seconds("PlaybackPositionTicks") == 0)
    }

    enum IncompleteRead: Error { case userData, playback }

    func userData(id: String, fallbackFavorite: Bool, verifying prior: EmbyUserData?) async throws -> EmbyUserData {
        let data = try await json("Users/\(account.userID)/Items/\(id)")
        guard data.string("Id") == id else {
            throw BeachError("无法确认当前账号的 Emby 播放记录。")
        }
        guard let user = data["UserData"] as? EmbyJSON else { throw IncompleteRead.userData }
        let remote = EmbyUserData(user, favorite: user.optionalFlag("IsFavorite") ?? fallbackFavorite)
        // A sparse GET cannot confirm that another device cleared a known resume.
        if let prior, prior.position > 0 || prior.played,
           !remote.played, (remote.lastPlayed ?? "").isEmpty, remote.playCountMissing == true || remote.playCount != 0,
           user.seconds("PlaybackPositionTicks") == nil {
            throw IncompleteRead.playback
        }
        return remote
    }

    func image(id: String, tag: String? = nil, width: Int = 600) async throws -> Data {
        var params = ["MaxWidth":String(width), "Quality":"88", "Format":"jpg"]
        params["Tag"] = tag
        return try await send("Items/\(id)/Images/Primary", params: params)
    }

    func backdrop(id: String, index: Int, width: Int = 1600) async throws -> Data {
        try await send("Items/\(id)/Images/Backdrop/\(index)",
                       params: ["MaxWidth":String(width), "Quality":"90", "Format":"jpg"])
    }

    func favorite(id: String, value: Bool) async throws {
        _ = try await send("Users/\(account.userID)/FavoriteItems/\(id)", method: value ? "POST" : "DELETE")
    }

    func played(id: String, value: Bool) async throws {
        _ = try await send("Users/\(account.userID)/PlayedItems/\(id)", method: value ? "POST" : "DELETE")
    }

    func report(id: String, sourceID: String, playback: EmbyPlaybackReport, position: Double, paused: Bool,
                event: EmbyReport) async throws {
        guard position.isFinite, position >= 0, position < 1e11 else { throw BeachError("播放时间无效。") }
        var value: EmbyJSON = ["ItemId":id, "PositionTicks":Int64((position * 10_000_000).rounded()),
                               "PlaySessionId":playback.sessionID, "IsPaused":paused, "CanSeek":true,
                               "PlayMethod":playback.method]
        if !sourceID.isEmpty { value["MediaSourceId"] = sourceID }
        _ = try await send("Sessions/" + event.rawValue, method: "POST", body: value)
    }

    func playbackInfo(id: String, sourceID: String? = nil, forPlayback: Bool = true,
                      retainRemoteURL: Bool = false) async throws -> EmbyPlayback {
        var body: EmbyJSON = ["UserId":account.userID, "EnableDirectPlay":true, "EnableDirectStream":true,
                              "EnableTranscoding":false, "AutoOpenLiveStream":false, "IsPlayback":forPlayback]
        if let sourceID, !sourceID.isEmpty { body["MediaSourceId"] = sourceID }
        if forPlayback { body["DeviceProfile"] = EmbyRoute.direct.profile }
        let data = try await json("Items/\(id)/PlaybackInfo", body: body, timeout: 6)
        let sources = data.rows("MediaSources").compactMap {
            EmbySource($0, retainRemoteURL: forPlayback || retainRemoteURL)
        }
        guard !sources.isEmpty else { throw BeachError("当前 Emby 版本没有可播放的片源。") }
        return EmbyPlayback(sources: sources, sessionID: data.string("PlaySessionId") ?? UUID().uuidString)
    }

    func directURL(info: EmbyPlayback, sourceID: String?) async throws -> URL? {
        let selected = info.sources.first { sourceID == nil || sourceID == "" || $0.id == sourceID }
        guard let selected, !selected.requiresHeaders,
              let raw = selected.path, !containsToken(raw),
              let parts = URLComponents(string: raw), let host = parts.host,
              let scheme = parts.scheme?.lowercased(), ["http","https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 80), let value = parts.url,
              host.lowercased() != URL(string: account.address)?.host?.lowercased() || parts.port != URL(string: account.address)?.port
        else { return nil }
        try Connection.checkHost(host)
        if RedirectTarget.isLocal(host) {
            let target = try await RedirectTarget.resolve(value, allowMedia: true)
            return containsToken(target.absoluteString) ? nil : target
        }
        return value
    }

    private func containsToken(_ url: String) -> Bool {
        !account.token.isEmpty && (url.contains(account.token) || url.removingPercentEncoding?.contains(account.token) == true)
    }

    // An explicit preview of the original file needs no playback or transcode session.
    func previewURL(for source: BeachSource) throws -> URL {
        var params = ["Static": "true", "DeviceId": account.deviceID, "api_key": account.token]
        if !source.mediaID.isEmpty { params["MediaSourceId"] = source.mediaID }
        return try url("Videos/\(source.itemID)/stream", params)
    }

    func relayURL(id: String, sourceID: String) async throws -> URL {
        try await serverStream(id: id, sourceID: sourceID, route: .original).url
    }

    func serverStream(id: String, sourceID: String, route: EmbyRoute,
                      beforeHLS: () async throws -> Void = {}) async throws -> EmbyStream {
        let copy = route != .transcode
        var body: EmbyJSON = ["UserId": account.userID, "EnableDirectPlay": !route.hls,
                              "EnableDirectStream": !route.hls, "EnableTranscoding": true,
                              "AllowVideoStreamCopy": copy, "AllowAudioStreamCopy": copy,
                              "DeviceProfile": route.profile, "MaxStreamingBitrate": 120_000_000,
                              "AutoOpenLiveStream": false, "IsPlayback": true]
        if !sourceID.isEmpty { body["MediaSourceId"] = sourceID }
        let info: EmbyJSON
        do {
            info = try await json("Items/\(id)/PlaybackInfo", body: body, timeout: 5)
        } catch let error as BeachError where error.status == 401 || error.status == 403 {
            throw error
        } catch {
            guard route == .original else { throw error }
            // Older servers may support the static endpoint without PlaybackInfo.
            info = [:]
        }
        try Task.checkCancellation()
        let selected = info.rows("MediaSources").first { sourceID.isEmpty || $0.string("Id") == sourceID }
        // Legacy servers can omit the list. An explicit list supersedes the cached selection.
        if info["MediaSources"] is [Any], selected == nil {
            throw BeachError("该片源已不可用，请重新选择。")
        }
        let mediaID = selected?.string("Id") ?? sourceID
        let sessionID = info.string("PlaySessionId") ?? UUID().uuidString
        var params = ["DeviceId": account.deviceID, "api_key": account.token, "PlaySessionId": sessionID]
        if !route.hls { params["Static"] = "true" }
        if !mediaID.isEmpty { params["MediaSourceId"] = mediaID }
        let fallback = try url("Videos/\(id)/stream", params)
        if route.hls {
            if route == .remux, let tracks = selected?.rows("MediaStreams") {
                // Do not call an implicit re-encode a remux. Our HLS target is AVC/AAC.
                for (type, codec) in [("Video", "h264"), ("Audio", "aac")] {
                    if let input = tracks.first(where: { $0.string("Type") == type })?.string("Codec"),
                       input.lowercased() != codec { throw BeachError("该编码需要转码。") }
                }
            }
            guard let stream = selected?.string("TranscodingUrl"),
                  let target = relayStream(stream, fallback: fallback, hls: true) else {
                throw BeachError("Emby 未提供兼容的 HLS 地址，请检查服务器转码权限。")
            }
            try await beforeHLS()
            let variant = try await EmbyHLS.variant(master: target, session: session)
            return EmbyStream(url: variant, route: route, sessionID: sessionID)
        }
        let target = selected?.string("DirectStreamUrl").flatMap { relayStream($0, fallback: fallback) }
        return EmbyStream(url: target ?? fallback, route: .original, sessionID: sessionID)
    }

    // Keep credentials on the configured server, including its reverse-proxy base path.
    private func relayStream(_ stream: String, fallback: URL, hls: Bool = false) -> URL? {
        guard var target = URLComponents(url: fallback, resolvingAgainstBaseURL: false),
              let supplied = URLComponents(string: stream), supplied.user == nil, supplied.password == nil,
              supplied.fragment == nil, !stream.contains("\\") else { return nil }
        if supplied.host != nil || supplied.scheme != nil {
            guard supplied.scheme?.lowercased() == target.scheme?.lowercased(),
                  supplied.host?.lowercased() == target.host?.lowercased(),
                  supplied.port == target.port else { return nil }
        }
        let path = supplied.path.split(separator: "/")
        let expected = target.path.split(separator: "/")
        guard path.count >= 3, path[path.count - 3].lowercased() == "videos",
              path[path.count - 2] == expected[expected.count - 2], let leaf = path.last else { return nil }
        let name = leaf.lowercased()
        if hls {
            guard ["master.m3u8", "main.m3u8"].contains(name) else { return nil }
        } else {
            guard name == "stream" || (name.hasPrefix("stream.") && Self.safeID(String(leaf.dropFirst(7)))) else { return nil }
        }
        let prefix = path.dropLast(3)
        guard prefix.isEmpty || prefix.map({ $0.lowercased() }) == ["emby"] ||
              prefix.elementsEqual(expected.dropLast(3)) else { return nil }
        target.path = String(target.path.dropLast("stream".count)) + leaf
        var query = supplied.queryItems ?? []
        for item in target.queryItems ?? [] {
            let name = item.name.lowercased()
            if name == "mediasourceid", query.contains(where: { $0.name.lowercased() == name && $0.value != item.value }) {
                return nil
            }
            if ["api_key", "deviceid", "playsessionid"].contains(name) {
                query.removeAll { $0.name.lowercased() == name }
            }
            if !query.contains(where: { $0.name.lowercased() == name }) { query.append(item) }
        }
        target.queryItems = query
        target.percentEncodedQuery = target.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return target.url
    }
}
