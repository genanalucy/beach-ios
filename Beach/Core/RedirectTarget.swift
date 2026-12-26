import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Use a separate session from Peach. Stop at the first response, even if the
// server ignores Range and starts sending the entire film.
final class RedirectTarget: NSObject, URLSessionDataDelegate {
    private let headers = AsyncStream<HTTPURLResponse>.makeStream(bufferingPolicy: .bufferingOldest(1))

    // SmartStrm's signed CDN URL can be bound to this exact User-Agent.
    static let playbackUserAgent = "Mozilla/5.0"

    static func request(for source: URL) -> URLRequest {
        var request = URLRequest(url: source, timeoutInterval: 12)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(playbackUserAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    static func resolve(_ source: URL, allowMedia: Bool = false) async throws -> URL {
        let delegate = RedirectTarget()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request(for: source))
        try Task.checkCancellation()
        task.resume()
        for await response in delegate.headers.stream {
            try Task.checkCancellation()
            return try destination(response, from: source, allowMedia: allowMedia)
        }
        try Task.checkCancellation()
        throw BeachError("无法访问 STRM 入口，请检查内网地址和 WireGuard 连接。")
    }

    static func destination(_ response: HTTPURLResponse, from source: URL, allowMedia: Bool = false) throws -> URL {
        let status = response.statusCode
        if allowMedia, status == 200 || status == 206 {
            let mime = response.mimeType?.lowercased() ?? ""
            if mime.hasPrefix("video/") || ["application/octet-stream", "application/vnd.apple.mpegurl",
                "application/x-mpegurl", "application/mp4"].contains(mime) {
                return source
            }
        }
        guard [301, 302, 303, 307, 308].contains(status) else {
            throw BeachError("STRM 入口返回 HTTP \(status)，未跳转。已停止播放。")
        }
        guard let location = response.value(forHTTPHeaderField: "Location"),
              let url = URL(string: location, relativeTo: source)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 80) else {
            throw BeachError("跳转地址无效。")
        }
        try Connection.checkHost(host)
        if allowMedia, url.scheme == source.scheme, host == source.host?.lowercased(),
           url.port == source.port, url != source { return url }
        guard host != source.host?.lowercased(), !isLocal(host) else {
            throw BeachError("跳转仍指向原主机或内网，已停止播放。")
        }
        return url
    }

    static func isLocal(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if name.contains(":") {
            return name.hasPrefix("fc") || name.hasPrefix("fd") || name.hasPrefix("fe80:") ||
                   name.hasPrefix("::ffff:")
        }
        let parts = name.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return !name.contains(".") || name.hasSuffix(".local") }
        return parts[0] == 10 || parts[0] == 127 || parts[0] == 0 ||
               (parts[0] == 192 && parts[1] == 168) ||
               (parts[0] == 172 && (16...31).contains(parts[1])) ||
               (parts[0] == 169 && parts[1] == 254)
    }

    private func finish(_ response: URLResponse?) {
        if let http = response as? HTTPURLResponse { headers.continuation.yield(http) }
        headers.continuation.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(response)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        finish(response)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task.response)
    }
}
