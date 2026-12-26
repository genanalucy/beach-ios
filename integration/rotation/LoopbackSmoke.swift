import Foundation

enum LoopbackSmoke {
    private enum Failure: Error {
        case request(String, code: Int)
        case response(String, status: Int, bytes: Int, contentRange: String?)
    }

    static func run() async throws {
        let total = 2_097_352
        let server = VideoLoopback(total: Int64(total), mime: "video/mp4") { offset in
            switch offset {
            case 0: return Data(repeating: 0, count: 2_097_152)
            case 2_097_152: return Data(repeating: 1, count: 200)
            default: throw URLError(.badServerResponse)
            }
        }
        defer { server.stop() }
        let url = try await server.start()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func check(_ name: String, method: String = "GET", range: String? = nil, wrongPath: Bool = false,
                   status: Int, contentRange: String? = nil, body: Data = Data()) async throws {
            var request = URLRequest(url: wrongPath ? url.appendingPathComponent("other") : url)
            request.httpMethod = method
            request.setValue(range, forHTTPHeaderField: "Range")
            let result: (Data, URLResponse)
            do { result = try await session.data(for: request) }
            catch { throw Failure.request(name, code: (error as NSError).code) }
            let response = result.1 as? HTTPURLResponse
            let received = response?.value(forHTTPHeaderField: "Content-Range")
            guard response?.statusCode == status, received == contentRange, result.0 == body,
                  response?.value(forHTTPHeaderField: "Accept-Ranges") == "bytes",
                  response?.value(forHTTPHeaderField: "Content-Length") == String(method == "HEAD" ? total : body.count)
            else {
                throw Failure.response(name, status: response?.statusCode ?? -1,
                                       bytes: result.0.count, contentRange: received)
            }
        }

        try await check("head", method: "HEAD", status: 200)
        try await check("cross-block", range: "bytes=2097150-2097153", status: 206,
                        contentRange: "bytes 2097150-2097153/\(total)", body: Data([0, 0, 1, 1]))
        try await check("suffix", range: "bytes=-2", status: 206,
                        contentRange: "bytes 2097350-2097351/\(total)", body: Data([1, 1]))
        try await check("open-ended", range: "bytes=2097349-", status: 206,
                        contentRange: "bytes 2097349-2097351/\(total)", body: Data([1, 1, 1]))
        try await check("past-end", range: "bytes=\(total)-", status: 416, contentRange: "bytes */\(total)")
        try await check("wrong-path", wrongPath: true, status: 404)
    }
}
