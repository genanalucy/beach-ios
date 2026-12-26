import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum EmbyHLS {
    static func variant(master: URL, session: URLSession) async throws -> URL {
        guard let scheme = master.scheme?.lowercased(), ["http", "https"].contains(scheme),
              master.host != nil, master.user == nil, master.password == nil, master.fragment == nil else {
            throw URLError(.badURL)
        }
        // Bound the whole fetch even if the server keeps sending a trickle of bytes.
        let data = try await withThrowingTaskGroup(of: Data.self) { tasks in
            tasks.addTask {
                let request = URLRequest(url: master, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url == master, data.count <= 2 * 1024 * 1024 else {
                    throw URLError(.badServerResponse)
                }
                return data
            }
            tasks.addTask {
                try await Task.sleep(for: .seconds(5))
                throw URLError(.timedOut)
            }
            defer { tasks.cancelAll() }
            guard let result = try await tasks.next() else { throw CancellationError() }
            return result
        }
        try Task.checkCancellation()
        guard let text = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "#EXTM3U" else { throw URLError(.badServerResponse) }
        guard let tag = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else {
            guard lines.contains(where: { $0.hasPrefix("#EXTINF:") || $0.hasPrefix("#EXT-X-TARGETDURATION:") })
            else { throw URLError(.badServerResponse) }
            return master
        }
        // Resolve the raw URI without rebuilding signed query items.
        guard let uri = lines.dropFirst(tag + 1).first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              !uri.contains("\\"), let url = URL(string: uri, relativeTo: master)?.absoluteURL,
              url.scheme?.lowercased() == scheme, url.host?.lowercased() == master.host?.lowercased(),
              url.port == master.port, url.user == nil, url.password == nil, url.fragment == nil,
              sameDirectory(url, master),
              url.pathExtension.lowercased() == "m3u8",
              !url.lastPathComponent.contains("%"), !url.lastPathComponent.contains("/"),
              !url.lastPathComponent.contains("\\") else {
            throw URLError(.badURL)
        }
        return url
    }

    // Some Emby versions use different casing for the Videos route.
    private static func sameDirectory(_ url: URL, _ master: URL) -> Bool {
        func directory(_ value: URL) -> [String] {
            var parts = value.deletingLastPathComponent().pathComponents
            if parts.count >= 2, parts[parts.count - 2].lowercased() == "videos" {
                parts[parts.count - 2] = "videos"
            }
            return parts
        }
        return directory(url) == directory(master)
    }
}
