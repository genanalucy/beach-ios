import Foundation
import Network

/// A single seekable object on the device. The remote URL and credentials never
/// enter the listener, and the request path cannot select another resource.
final class VideoLoopback: @unchecked Sendable {
    private typealias Read = @Sendable (Int64) async throws -> Data
    private static let block: Int64 = 2 * 1024 * 1024
    private let total: Int64
    private let mime: String
    private let path: String
    private let read: Read

    // All listener state, including the one-shot startup continuation, lives on this queue.
    private let queue = DispatchQueue(label: "app.beach.video.loopback")
    private var listener: NWListener?
    private var pending: CheckedContinuation<URL, Error>?
    private var stopped = false
    private var clients: [UUID: (NWConnection, Task<Void, Never>)] = [:]

    init(total: Int64, mime: String, read: @escaping @Sendable (Int64) async throws -> Data) {
        self.total = total
        self.read = read
        let type = mime.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
        let extensions = ["video/mp4": "mp4", "video/quicktime": "mov", "video/x-m4v": "m4v",
                          "video/x-matroska": "mkv", "video/webm": "webm", "video/mp2t": "ts",
                          "video/x-msvideo": "avi", "video/mpeg": "mpeg"]
        self.mime = extensions[type] == nil ? "application/octet-stream" : type
        self.path = "/\(UUID().uuidString)/media.\(extensions[type] ?? "mp4")"
    }

    func start() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !stopped, listener == nil, total > 0 else {
                        continuation.resume(throwing: URLError(.cannotOpenFile))
                        return
                    }
                    pending = continuation
                    do {
                        let parameters = NWParameters.tcp
                        parameters.requiredInterfaceType = .loopback
                        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                        let server = try NWListener(using: parameters)
                        listener = server
                        server.stateUpdateHandler = { [weak self] state in self?.changed(state) }
                        server.newConnectionHandler = { [weak self] connection in
                            guard let self else { connection.cancel(); return }
                            self.accept(connection)
                        }
                        server.start(queue: queue)
                        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                            if self?.pending != nil { self?.shutdown(URLError(.timedOut)) }
                        }
                    } catch { shutdown(error) }
                }
            }
        } onCancel: { self.stop() }
    }

    func stop() { queue.async { self.shutdown(CancellationError()) } }

    deinit { shutdown(CancellationError()) }

    private func changed(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener?.port,
                  let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") else {
                shutdown(URLError(.cannotConnectToHost))
                return
            }
            pending?.resume(returning: url)
            pending = nil
        case .failed(let error): shutdown(error)
        case .cancelled: shutdown(CancellationError())
        default: break
        }
    }

    private func shutdown(_ error: Error) {
        guard !stopped else { return }
        stopped = true
        pending?.resume(throwing: error)
        pending = nil
        listener?.cancel()
        listener = nil
        for (connection, task) in clients.values {
            task.cancel()
            connection.cancel()
        }
        clients.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, clients.count < 12,
              case .hostPort(.ipv4(let peer), _) = connection.endpoint,
              peer.rawValue == Data([127, 0, 0, 1]) else { connection.cancel(); return }
        let id = UUID()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(id)
            default: break
            }
        }
        connection.start(queue: queue)
        let task = Task { [weak self, path, total, mime, read, queue] in
            try? await Self.serve(connection, path: path, total: total, mime: mime, read: read)
            queue.async { [weak self] in self?.close(id) }
        }
        clients[id] = (connection, task)
    }

    private func close(_ id: UUID) {
        guard let (connection, task) = clients.removeValue(forKey: id) else { return }
        task.cancel()
        connection.cancel()
    }

    private static func header(_ connection: NWConnection) async throws -> [String] {
        var bytes = Data()
        let separator = Data("\r\n\r\n".utf8)
        while bytes.count < 16384 {
            try Task.checkCancellation()
            let part: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
                }
            }
            bytes.append(part)
            if let end = bytes.range(of: separator)?.lowerBound {
                return String(decoding: bytes[..<end], as: UTF8.self).components(separatedBy: "\r\n")
            }
        }
        throw URLError(.badServerResponse)
    }

    private static func send(_ data: Data, to connection: NWConnection, final: Bool) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func serve(_ connection: NWConnection, path: String, total: Int64,
                              mime: String, read: Read) async throws {
        let lines = try await header(connection)
        let fields = lines[0].split(separator: " ")
        let common = "Connection: close\r\nCache-Control: no-store\r\nAccept-Ranges: bytes\r\n"
        guard fields.count == 3, fields[1] == path, fields[0] == "GET" || fields[0] == "HEAD" else {
            let reply = "HTTP/1.1 404 Not Found\r\n" + common + "Content-Length: 0\r\n\r\n"
            return try await send(Data(reply.utf8), to: connection, final: true)
        }
        let ranges = lines.dropFirst().compactMap { line -> String? in
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].lowercased() == "range" else { return nil }
            return pair[1].trimmingCharacters(in: .whitespaces)
        }
        guard ranges.count <= 1, let span = byteRange(ranges.first, total: total) else {
            let reply = "HTTP/1.1 416 Range Not Satisfiable\r\n" + common +
                "Content-Range: bytes */\(total)\r\nContent-Length: 0\r\n\r\n"
            return try await send(Data(reply.utf8), to: connection, final: true)
        }
        var response = ranges.isEmpty ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
        if !ranges.isEmpty {
            response += "Content-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(total)\r\n"
        }
        response += common + "Content-Type: \(mime)\r\nContent-Length: \(span.count)\r\n\r\n"
        let head = fields[0] == "HEAD"
        try await send(Data(response.utf8), to: connection, final: head)
        guard !head else { return }

        // Await each socket write before asking the cache for the next aligned block.
        var cursor = span.lowerBound
        while cursor < span.upperBound {
            try Task.checkCancellation()
            let base = cursor / block * block
            let data = try await read(base)
            guard data.count == Int(min(block, total - base)) else { throw URLError(.cannotDecodeRawData) }
            let end = min(span.upperBound, base + Int64(data.count))
            let startIndex = data.startIndex + Int(cursor - base)
            let part = data[startIndex..<(startIndex + Int(end - cursor))]
            try await send(part, to: connection, final: end == span.upperBound)
            cursor = end
        }
    }

    static func byteRange(_ value: String?, total: Int64) -> Range<Int64>? {
        guard total > 0 else { return nil }
        guard let value else { return 0..<total }
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let ends = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty {
            guard let suffix = Int64(ends[1]), suffix > 0 else { return nil }
            return max(0, total - suffix)..<total
        }
        guard let start = Int64(ends[0]), start >= 0, start < total else { return nil }
        if ends[1].isEmpty { return start..<total }
        guard let last = Int64(ends[1]), last >= start else { return nil }
        return start..<(min(last, total - 1) + 1)
    }
}
