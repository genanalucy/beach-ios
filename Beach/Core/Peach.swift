import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct BeachError: LocalizedError, Equatable {
    let message: String
    let status: Int?
    init(_ message: String, status: Int? = nil) {
        self.message = message
        self.status = status
    }
    var errorDescription: String? { message }
}

struct Connection: Codable, Equatable {
    var address = ""
    var token = ""
    var directKey = ""
    var redirectOnly: Bool?

    func checked() throws -> Connection {
        let trim = CharacterSet.whitespacesAndNewlines
        let value = address.trimmingCharacters(in: trim)
        guard !value.isEmpty else { throw BeachError("请填写 Beach 服务器地址。") }
        guard var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", (1...65535).contains(parts.port ?? 80)
        else { throw BeachError("请输入 Beach 的完整地址和端口，不含路径或账号。") }
        try Self.checkHost(host)
        parts.path = ""
        parts.scheme = scheme
        parts.host = host
        let token = token.trimmingCharacters(in: trim)
        let directKey = directKey.trimmingCharacters(in: trim)
        guard !token.isEmpty else { throw BeachError("请填写 Beach 手机口令，可在电脑管理后台查看。") }
        guard let address = parts.url?.absoluteString,
              token.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw BeachError("访问口令格式有误，请检查是否包含空格或换行。") }
        if !directKey.isEmpty {
            guard directKey.count == 64, directKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  directKey != token else { throw BeachError("直连密钥需要 64 位小写十六进制字符，并与访问口令不同。") }
        }
        return Connection(address: address, token: token, directKey: directKey, redirectOnly: redirectOnly)
    }

    static func checkHost(_ host: String) throws {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        guard !["localhost", "::1", "::", "0.0.0.0"].contains(name), !name.hasPrefix("127.") else {
            throw BeachError("该地址指向手机自身。请使用 iPhone 能访问的电脑局域网地址。")
        }
    }
}

struct Film: Codable, Identifiable, Equatable {
    let id: Int
    let name: String
    let catalogTitle: String?
    let originalTitle: String?
    let location: String?
    let isStrm: Bool?
    let duration: Double?
    let coverKey: String?
    let hasThumb: Bool?
    let hasLocalPoster: Bool?
    var tags: [String] = []
    var performers: [String] = []
    var code: String?
    var studio: String?
    var releaseDate: String?
    var width: Int?
    var height: Int?
    var coverVersion: String?
    var landscapeVersion: String?
    var series: String?
    var recommendationReason: String?
    var state = FilmState()
    var embySources: [BeachSource]?
    var sourceKey: String?
    var explicitSource: Bool?
    var markedSources: [String]?
    var sourceStates: [String: FilmState]?

    var title: String {
        [catalogTitle, originalTitle, (name as NSString).deletingPathExtension]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? name
    }
    var pointer: Bool { isStrm == true || name.lowercased().hasSuffix(".strm") }
    var playable: Bool { location != "online" && !name.lowercased().hasSuffix(".iso") }
    var format: String {
        let ext = (name as NSString).pathExtension
        return pointer ? "STRM" : (ext.isEmpty ? "视频" : String(ext.uppercased().prefix(6)))
    }
}

extension Film {
    // Different Peach releases use strings or named objects in these two lists.
    private struct LabelValue: Decodable {
        let value: String?
        enum Keys: CodingKey { case name, title, label }

        init(from decoder: Decoder) throws {
            if let object = try? decoder.container(keyedBy: Keys.self) {
                value = [Keys.name, .title, .label].compactMap { try? object.decode(String.self, forKey: $0) }.first
            } else {
                value = try? decoder.singleValueContainer().decode(String.self)
            }
        }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? {
            if let value = try? fields.decode(String.self, forKey: key) { return value }
            return (try? fields.decode(Int.self, forKey: key)).map(String.init)
        }
        func flag(_ key: CodingKeys) -> Bool? {
            if let value = try? fields.decode(Bool.self, forKey: key) { return value }
            switch string(key)?.lowercased() {
            case "1", "true": return true
            case "0", "false": return false
            default: return nil
            }
        }
        func labels(_ key: CodingKeys) -> [String] {
            let list = (try? fields.decode([LabelValue].self, forKey: key))?.compactMap(\.value)
                ?? string(key).map { [$0] } ?? []
            return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }

        if let value = try? fields.decode(Int.self, forKey: .id) { id = value }
        else if let value = string(.id).flatMap(Int.init) { id = value }
        else { throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "Missing media ID") }
        name = try fields.decode(String.self, forKey: .name)
        catalogTitle = string(.catalogTitle)
        originalTitle = string(.originalTitle)
        location = string(.location)
        isStrm = flag(.isStrm)
        let seconds = (try? fields.decode(Double.self, forKey: .duration)) ?? string(.duration).flatMap(Double.init)
        duration = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        coverKey = string(.coverKey)
        hasThumb = flag(.hasThumb)
        hasLocalPoster = flag(.hasLocalPoster)
        tags = labels(.tags)
        performers = labels(.performers)
        code = string(.code)
        studio = string(.studio)
        releaseDate = string(.releaseDate)
        width = string(.width).flatMap(Int.init)
        height = string(.height).flatMap(Int.init)
        coverVersion = string(.coverVersion)
        landscapeVersion = string(.landscapeVersion)
        series = string(.series)
        recommendationReason = string(.recommendationReason)
        state = try fields.decodeIfPresent(FilmState.self, forKey: .state) ?? FilmState()
        embySources = try fields.decodeIfPresent([BeachSource].self, forKey: .embySources)
        sourceKey = string(.sourceKey)
        explicitSource = flag(.explicitSource)
        markedSources = try fields.decodeIfPresent([String].self, forKey: .markedSources)
        sourceStates = try fields.decodeIfPresent([String: FilmState].self, forKey: .sourceStates)
    }
}

struct LibraryPage: Codable {
    let items: [Film]
    let hasMore: Bool
}

// Never forward an API token or the direct access key to a redirect target.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Peach {
    let emby: EmbyStore?
    private enum DirectLinkError: Error { case endpointMissing }
    let connection: Connection
    private let session: URLSession
    private static let ephemeral: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    init(_ connection: Connection, session: URLSession? = nil) throws {
        emby = nil
        self.connection = try connection.checked()
        self.session = session ?? Self.ephemeral
    }

    init(emby: EmbyStore) {
        self.emby = emby
        connection = Connection()
        session = Self.ephemeral
    }

    func resolveSource(_ source: BeachSource, relay: Bool) async throws -> URL {
        guard let emby else { throw BeachError("没有连接 Emby") }
        return try await emby.resolve(source, relay: relay)
    }

    func preloadLink(for film: Film) async throws -> URL {
        if let emby {
            guard let source = film.selectedSource, source.strm else { throw BeachError("片源不支持预加载") }
            return try await emby.resolve(source, relay: false, forPlayback: false)
        }
        guard film.pointer else { throw BeachError("片源不支持预加载") }
        return try await playback(film)
    }

    func data(_ path: String, _ params: [String: String], post: Bool = false, body: Data? = nil) async throws -> Data {
        if let emby {
            return try await emby.route(path, params, body: body)
        }
        guard var parts = URLComponents(string: connection.address) else { throw BeachError("未连接服务器") }
        parts.path = path
        parts.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw BeachError("无法创建请求。") }
        let legacy = path == "/api/beach/strm"
        let direct = path == "/api/local-copy-direct-link"
        let assistant = path == "/api/beach/assistant"
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: assistant && body != nil ? 120 : 20)
        request.setValue(connection.token, forHTTPHeaderField: "X-Token")
        if legacy { request.setValue(connection.directKey, forHTTPHeaderField: "X-Beach-Key") }
        if post || body != nil {
            request.httpMethod = "POST"
            request.setValue(connection.address, forHTTPHeaderField: "Origin")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
        }
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 300..<400: throw BeachError("Beach 返回了重定向，请填写跳转后的服务地址。")
        case 401: throw BeachError("手机口令无效，请在服务器设置中更新。", status: 401)
        case let status where assistant:
            struct Failure: Decodable { let error: String }
            let reason = try? JSONDecoder().decode(Failure.self, from: data)
            throw BeachError(reason?.error ?? "助手请求失败（HTTP \(status)）", status: status)
        case 403 where legacy: throw BeachError("直连密钥无效，请核对服务端 BEACH_KEY。")
        case 403: throw BeachError("Beach 拒绝访问，请检查手机口令和来源设置。", status: 403)
        case 404 where direct, 405 where direct: throw DirectLinkError.endpointMissing
        case 422 where direct: throw BeachError("此影片没有可用的本地 STRM 文件。")
        case 502 where direct: throw BeachError("Beach 未能解析网盘直链，请检查 STRM 服务或重试。")
        case 404 where legacy: throw BeachError("未找到直连接口或影片，请检查直连密钥。")
        case 400 where legacy: throw BeachError("无法读取 STRM，请检查文件是否包含一条有效的网址。")
        case 404 where path == "/api/beach/home": throw BeachError("请连接独立的 Beach Server，并核对服务器端口。", status: 404)
        case let status: throw BeachError("Beach 请求失败（HTTP \(status)）。", status: status)
        }
    }

    func library(search: String, offset: Int, limit: Int = 60) async throws -> LibraryPage {
        let data = try await data("/api/items", [
            "q": search, "thumb": "0", "count": "0", "offset": String(offset),
            "limit": String(min(200, max(1, limit))), "sort": "id"
        ])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(LibraryPage.self, from: data)
    }

    func item(id: Int) async throws -> Film {
        let data = try await data("/api/item", ["id": String(id)])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let film = try decoder.decode(Film.self, from: data)
        guard film.id == id, film.playable else {
            throw BeachError("该影片没有可播放的本地文件。")
        }
        return film
    }

    func artwork(_ film: Film, landscape: Bool = false, prepare: (Data) -> Data? = { $0 }) async throws -> Data? {
        if landscape {
            if let emby {
                return prepare(try await emby.picture(film.id, index: 0, sourceID: film.selectedSource?.id))
            }
            return prepare(try await detailImage(id: film.id, index: 0))
        }
        if let emby { return prepare(try await emby.artwork(film)) }
        var sources: [(String, [String: String])] = []
        if let key = film.coverKey, !key.isEmpty {
            sources.append(("/cover", ["code": key, "thumb": "1"]))
        }
        let id = ["id": String(film.id)]
        if film.hasLocalPoster == true { sources.append(("/poster", id)) }
        if film.hasThumb == true { sources.append(("/thumb", id)) }
        for (path, params) in sources {
            try Task.checkCancellation()
            do {
                let bytes = try await data(path, params)
                try Task.checkCancellation()
                if !bytes.isEmpty, let image = prepare(bytes) { return image }
            } catch let error as BeachError where error.status == 404 || error.status == 410 {
                // Artwork can disappear between loading the catalogue and opening the card.
                continue
            }
        }
        return nil
    }

    func playback(_ film: Film, viaPeach: Bool = false) async throws -> URL {
        if let emby, let sources = film.embySources,
           let chosen = sources.first(where: { $0.id == film.sourceKey }) ?? sources.first {
            return try await emby.resolve(chosen, relay: viaPeach)
        }
        guard film.playable else { throw BeachError("该影片没有可播放的本地文件。") }
        let direct = film.pointer && !viaPeach
        let params = ["id": String(film.id)]
        let payload: Data
        var resolvePointer = false
        var resolvedByServer = false
        if direct {
            do {
                // This endpoint returns the final CDN URL, after resolving SmartStrm.
                payload = try await data("/api/local-copy-direct-link", params, post: true)
                resolvedByServer = true
            } catch DirectLinkError.endpointMissing {
                guard !connection.directKey.isEmpty else {
                    throw BeachError("Beach 暂未提供该影片的直连地址。")
                }
                payload = try await data("/api/beach/strm", params)
                resolvePointer = connection.redirectOnly == true
            }
        } else {
            payload = try await data("/api/external-playback", params, post: true)
        }
        struct Link: Decodable { let url: String }
        let link = try JSONDecoder().decode(Link.self, from: payload).url
        if direct {
            guard !link.contains("\\"), !link.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
                  let parts = URLComponents(string: link), let host = parts.host, !host.isEmpty,
                  ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
                  (1...65535).contains(parts.port ?? 80), parts.user == nil, parts.password == nil,
                  let url = parts.url else { throw BeachError("STRM 仅支持不含账号密码的 HTTP 或 HTTPS 地址。") }
            try Connection.checkHost(host)
            if resolvedByServer, RedirectTarget.isLocal(host) || host.lowercased() == URL(string: connection.address)?.host?.lowercased() {
                throw BeachError("直连地址仍指向内网或 Beach 服务器，请检查网盘跳转设置。")
            }
            if resolvePointer {
                return try await RedirectTarget.resolve(url)
            }
            return url
        }
        guard link.hasPrefix("/external-stream/\(film.id)?"),
              let url = URL(string: connection.address + link)
        else { throw BeachError("Beach 未返回有效的临时播放地址。") }
        return url
    }
}
