import Foundation
import Network

/// A single seekable object on the device. The remote URL and credentials never
/// enter the listener, and the request path cannot select another resource.
final class VideoLoopback: @unchecked Sendable {
    private typealias Read = @Sendable (Range<Int64>) async throws -> Data
    private static let block = VideoDisk.chunkSize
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

    init(total: Int64, mime: String, read: @escaping @Sendable (Range<Int64>) async throws -> Data) {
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

    private static func timeout(_ connection: NWConnection, seconds: Int) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            connection.cancel()
        }
    }

    private static func header(_ connection: NWConnection, buffer: inout VideoLoopbackRequest.Buffer,
                               path: String, total: Int64) async throws -> VideoLoopbackRequest? {
        let idle = timeout(connection, seconds: 10)
        defer { idle.cancel() }
        while !buffer.finished {
            try Task.checkCancellation()
            if let request = try buffer.next(path: path, total: total) { return request }
            let part: (Data, Bool) = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (data ?? Data(), complete)) }
                }
            }
            buffer.append(part.0, complete: part.1)
        }
        return nil
    }

    private static func send(_ data: Data, to connection: NWConnection, final: Bool) async throws {
        try Task.checkCancellation()
        let stalled = timeout(connection, seconds: 60)
        defer { stalled.cancel() }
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
        var buffer = VideoLoopbackRequest.Buffer()
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let common = "Cache-Control: no-store\r\nAccept-Ranges: bytes\r\n"
        for index in 1...64 {
            try Task.checkCancellation()
            let request: VideoLoopbackRequest
            do {
                guard let next = try await header(connection, buffer: &buffer, path: path, total: total) else { return }
                request = next
            } catch let failure as VideoLoopbackRequest.Failure {
                var reply = "HTTP/1.1 \(failure.rawValue)\r\nConnection: close\r\n" + common
                if failure == .invalidRange { reply += "Content-Range: bytes */\(total)\r\n" }
                reply += "Content-Length: 0\r\n\r\n"
                return try await send(Data(reply.utf8), to: connection, final: true)
            }

            // Bound socket reuse without truncating a long open-ended playback range.
            let keep = request.keepAlive && index < 64 && !buffer.finished && ContinuousClock.now < deadline
            let span = request.span
            var response = request.partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            if request.partial {
                response += "Content-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(total)\r\n"
            }
            response += keep ? "Connection: keep-alive\r\n" : "Connection: close\r\n"
            response += common + "Content-Type: \(mime)\r\nContent-Length: \(span.count)\r\n\r\n"
            try await send(Data(response.utf8), to: connection, final: request.head && !keep)

            // Backpressure applies to a single complete block or its requested slice.
            var cursor = request.head ? span.upperBound : span.lowerBound
            while cursor < span.upperBound {
                try Task.checkCancellation()
                let end = cursor + min(span.upperBound - cursor, block - cursor % block)
                let part = try await read(cursor..<end)
                guard part.count == end - cursor else { throw URLError(.cannotDecodeRawData) }
                try await send(part, to: connection, final: !keep && end == span.upperBound)
                cursor = end
            }
            if !keep || ContinuousClock.now >= deadline { return }
        }
    }
}
