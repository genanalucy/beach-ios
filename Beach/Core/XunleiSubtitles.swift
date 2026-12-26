import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct XunleiSubtitle: Identifiable, Equatable, Sendable {
    var id: String { url.absoluteString }
    let name: String
    let detail: String
    let url: URL
}

// Based on EL's xunlei.subtitle.js. Only the film title and catalog code are
// inputs. Never reuse the signed playback URL or an authenticated session.
enum XunleiSubtitles {
    static func search(title: String, code: String, protocols: [AnyClass]? = nil) async throws -> [XunleiSubtitle] {
        let query = SubtitleQuery(title: title, code: code)
        for key in query.keys {
            try Task.checkCancellation()
            var parts = URLComponents(string: "https://api-shoulei-ssl.xunlei.com/oracle/subtitle")!
            parts.queryItems = [URLQueryItem(name: "name", value: key)]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let url = parts.url else { continue }
            let data = try await SubtitleHTTP.get(url, limit: 1024 * 1024, protocols: protocols)
            let matches = try query.results(data)
            if !matches.isEmpty { return matches }
        }
        return []
    }

    static func download(_ item: XunleiSubtitle) async throws -> Data {
        try await download(item, protocols: nil)
    }

    static func download(_ item: XunleiSubtitle, protocols: [AnyClass]?) async throws -> Data {
        try await SubtitleHTTP.get(item.url, limit: SubtitleDocument.maxBytes, protocols: protocols)
    }
}

private struct SubtitleQuery {
    let keys: [String]
    private let titleKey: String
    private let codePattern: NSRegularExpression?

    private static func compact(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func clean(_ input: String) -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("://"), !text.hasPrefix("/"), !text.contains("\\"),
              !text.contains("?"), text.utf8.count <= 1024 else { return "" }
        return text
    }

    init(title: String, code: String) {
        let title = Self.clean(title)
        let supplied = Self.clean(code)
        let pattern = #"(?i)(?<![a-z0-9])(?:FC2(?:[-_ ]?PPV)?[-_ ]?\d{5,8}|(?:1PONDO|T28|S2M|[a-z]{2,10})[-_ ]?\d{2,8}[a-z]?|\d{6,8})(?![a-z0-9])"#
        let extracted = title.range(of: pattern, options: .regularExpression).map { String(title[$0]) } ?? ""
        let code = (supplied.isEmpty ? extracted : supplied).uppercased()
            .replacingOccurrences(of: #"[_ ]+"#, with: "-", options: .regularExpression)
        let compact = Self.compact(code).uppercased()
        var variants: [String] = []
        if (2...48).contains(compact.count) {
            // Both the title and the returned filename may omit separators.
            let loose = compact.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[-_. ]*"#)
            let match = #"(?i)(?<![a-z0-9])"# + loose + #"(?![0-9])"#
            codePattern = try? NSRegularExpression(pattern: match)
            let rest = title.replacingOccurrences(of: match, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: " -_.:"))
            variants = [code, compact]
            if !rest.isEmpty { variants += [code + " " + rest, compact + " " + rest] }
        } else {
            codePattern = nil
        }
        let normalized = Self.compact(title)
        titleKey = normalized == compact.lowercased() ? "" : normalized
        var seen = Set<String>()
        keys = (variants + [title]).filter { $0.count >= 2 && seen.insert($0).inserted }
    }

    func results(_ data: Data) throws -> [XunleiSubtitle] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["code"], String(describing: code) == "0", let rows = json["data"] as? [Any] else {
            throw BeachError("迅雷字幕服务暂时不可用。")
        }
        var ranked: [(score: Double, subtitle: XunleiSubtitle)] = []
        for case let row as [String: Any] in rows {
            try Task.checkCancellation()
            let entry = SubtitleEntry(row)
            let name = entry.text("name", "title", "filename", "simplename")
            let titleMatch = !titleKey.isEmpty && (Self.compact(name).contains(titleKey)
                || Self.compact(entry.text("simplename")).contains(titleKey))
            let codeMatch = codePattern?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
            guard titleMatch || codeMatch, let url = SubtitleHTTP.validated(entry.text("url")),
                  let item = entry.subtitle(name: name, url: url) else { continue }
            ranked.append((entry.score + (titleMatch ? 1000 : 0), item))
        }
        ranked.sort { $0.score > $1.score }
        var seen = Set<String>()
        var matches: [XunleiSubtitle] = []
        for (_, subtitle) in ranked where seen.insert(subtitle.id).inserted {
            matches.append(subtitle)
            if matches.count == 10 { break }
        }
        return matches
    }
}

private struct SubtitleEntry {
    private var fields: [String: String] = [:]

    init(_ row: [String: Any]) {
        // The service uses both snake_case and PascalCase, and languages may be an array.
        for (key, value) in row {
            let string = value as? String ?? (value as? NSNumber)?.stringValue ?? (value as? [String])?.joined(separator: "、")
            guard let string, !string.isEmpty else { continue }
            fields[key.lowercased().replacingOccurrences(of: "_", with: "")] = string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func text(_ keys: String...) -> String { keys.lazy.compactMap { fields[$0] }.first ?? "" }

    private func number(_ input: String) -> Double {
        guard let value = Double(input), value.isFinite, value > 0 else { return 0 }
        return value
    }

    private var duration: Int {
        let raw = text("duration", "timelength", "length", "videoduration", "dur", "runtime", "playtime")
        let parts = raw.split(separator: ":")
        if (2...3).contains(parts.count) {
            return Int(min(parts.reduce(0.0) { $0 * 60 + number(String($1)) }, 86400))
        }
        // The current API reports milliseconds. Older responses use seconds.
        let n = number(raw)
        return Int(min(n > 86400 || fields["gcid"] != nil ? n / 1000 : n, 86400))
    }

    private var bytes: Double { number(text("filesize", "size", "filesizebytes", "subsize", "lengthbytes", "bytes")) }

    var score: Double {
        var result = ["1", "true"].contains(text("cidmatch").lowercased()) ? 100_000.0 : 0
        result += number(text("downcount", "download", "downloads")) / 10000
        result += number(text("score")) + number(text("fingerprintfscore", "fingerprintscore"))
        return result + (duration > 0 ? 50 : 0) + min(bytes / 1048576, 20)
    }

    func subtitle(name: String, url: URL) -> XunleiSubtitle? {
        let ext = (name as NSString).pathExtension.lowercased()
        let format = text("ext", "format").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let types = ["srt", "ass", "ssa", "vtt"]
        guard bytes <= Double(SubtitleDocument.maxBytes),
              ![ext, format, url.pathExtension.lowercased()].contains(where: { ["zip", "rar", "7z"].contains($0) }) else { return nil }
        let suffix = [ext, format, url.pathExtension.lowercased()].first { types.contains($0) }
        let filename = suffix.map { ext == $0 ? name : name + "." + $0 } ?? name
        let language = text("langs", "languages", "lang", "language")
        var details = [language.isEmpty ? "未知语言" : language]
        let seconds = duration
        if seconds > 0 {
            details.append(String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60))
        }
        if bytes > 0 { details.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
        return XunleiSubtitle(name: filename, detail: details.joined(separator: " · "), url: url)
    }
}

// One request per session. The serial delegate queue owns the byte buffer.
private final class SubtitleHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private var data = Data()
    private let result = AsyncThrowingStream<Data, Error>.makeStream()

    private init(limit: Int) { self.limit = limit }

    static func validated(_ raw: String) -> URL? {
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == (scheme == "https" ? 443 : 80),
              let host = parts.host?.lowercased(), host.hasSuffix(".xunlei.com") || host.hasSuffix(".geilijiasu.com")
        else { return nil }
        parts.scheme = "https"
        parts.port = nil
        return parts.url
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("ForwardWidgets/1.0.2", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        return request
    }

    static func get(_ url: URL, limit: Int, protocols: [AnyClass]?) async throws -> Data {
        try Task.checkCancellation()
        guard let target = validated(url.absoluteString) else { throw BeachError("迅雷字幕地址无效。") }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        if let protocols { config.protocolClasses = protocols }
        let delegate = SubtitleHTTP(limit: limit)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request(target)).resume()
        for try await data in delegate.result.stream {
            try Task.checkCancellation()
            return data
        }
        throw CancellationError()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.flatMap { Self.validated($0.absoluteString) }.map(Self.request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let ok = (response as? HTTPURLResponse)?.statusCode == 200 && response.expectedContentLength <= limit
        if !ok { result.continuation.finish(throwing: BeachError("迅雷字幕响应无效或过大。")) }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= limit - data.count else {
            result.continuation.finish(throwing: BeachError("迅雷字幕响应过大。"))
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error == nil { result.continuation.yield(data) }
        result.continuation.finish(throwing: error)
    }
}
