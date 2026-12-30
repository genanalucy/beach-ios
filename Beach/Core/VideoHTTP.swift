import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct VideoReply: Sendable {
    let data: Data
    let total: Int64
    let mime: String
    let validator: String

    static func allowsMedia(_ mime: String) -> Bool {
        let type = mime.lowercased()
        return !type.hasPrefix("text/") && !type.contains("json") &&
            !type.contains("mpegurl") && !type.contains("dash+xml")
    }
}

struct VideoFileVersion: Sendable {
    struct PrefixMismatch: Error {}

    let total: Int64
    let validator: String
    let prefix: Data

    // Compare only the bytes shared by the probe and this response callback.
    func matches(_ bytes: Data, at offset: Int64) -> Bool {
        guard offset < prefix.count else { return true }
        let expected = prefix.dropFirst(Int(offset)).prefix(bytes.count)
        return bytes.starts(with: expected)
    }
}

/// The resolver has already selected the URL. Reuse its connection across
/// reads, but never follow another redirect or let URLSession cache the response.
final class VideoHTTP: @unchecked Sendable {
    /// HTTP authorization failures need to remain distinguishable from an
    /// invalid range. A prepared read can be denied while a foreground read
    /// is still allowed to retry the same URL once it has been claimed.
    struct AccessDenied: Error, Sendable, Equatable {
        let statusCode: Int
    }

    private let url: URL
    private let receiver = VideoReceiver()
    private let session: URLSession

    init(url: URL, protocols: [AnyClass]? = nil) {
        self.url = url
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 15
        if let protocols { config.protocolClasses = protocols }
        session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
    }

    deinit {
        // Cancel each pending read once. Let URLSession drain its callbacks
        // without enumerating tasks while FoundationNetworking removes them.
        receiver.cancelAll()
        session.finishTasksAndInvalidate()
    }

    var downloaded: Int64 { receiver.downloaded }

    func cancel() { receiver.cancelAll() }

    func get(offset: Int64, length: Int64, wifiOnly: Bool = false, probe: Bool = false,
             version: VideoFileVersion? = nil) async throws -> VideoReply {
        try Task.checkCancellation()
        guard offset >= 0, length > 0, length <= VideoDisk.chunkSize, offset <= Int64.max - length,
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host != nil,
              url.user == nil, url.password == nil else { throw URLError(.badURL) }
        let timeout: TimeInterval = probe ? 3 : 15
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(RedirectTarget.playbackUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if wifiOnly {
            request.allowsCellularAccess = false
            #if !canImport(FoundationNetworking)
            request.allowsExpensiveNetworkAccess = false
            request.allowsConstrainedNetworkAccess = false
            #endif
        }
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task, offset: offset, length: length, version: version,
                               timeout: timeout, continuation: continuation)
            }
        } onCancel: { [receiver] in
            receiver.fail(id, CancellationError())
        }
        try Task.checkCancellation()
        return reply
    }
}

/// Reject whole-file responses at the header callback, before accepting body
/// bytes. The payload limit also applies when Content-Length is omitted.
private final class VideoReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Pending {
        let task: URLSessionDataTask
        let offset: Int64
        let length: Int64
        let version: VideoFileVersion?
        let continuation: CheckedContinuation<VideoReply, Error>
        var total: Int64 = 0
        var expected: Int = 0
        var mime = ""
        var validator = ""
        var data = Data()

        init(task: URLSessionDataTask, offset: Int64, length: Int64, version: VideoFileVersion?,
             continuation: CheckedContinuation<VideoReply, Error>) {
            self.task = task
            self.offset = offset
            self.length = length
            self.version = version
            self.continuation = continuation
        }

        func accept(_ response: HTTPURLResponse) -> Bool {
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            guard expected == 0, response.statusCode == 206, encoding == "identity",
                  let range = response.value(forHTTPHeaderField: "Content-Range"),
                  range.lowercased().hasPrefix("bytes ") else { return false }
            let fields = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[1].allSatisfy(\.isNumber),
                  let size = Int64(fields[1]), size > offset else { return false }
            let count = min(length, size - offset)
            guard fields[0] == "\(offset)-\(offset + count - 1)" else { return false }
            if let declared = response.value(forHTTPHeaderField: "Content-Length"), Int64(declared) != count {
                return false
            }
            total = size
            expected = Int(count)
            mime = response.mimeType ?? "application/octet-stream"
            guard VideoReply.allowsMedia(mime) else { return false }
            let tag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces) ?? ""
            let modified = response.value(forHTTPHeaderField: "Last-Modified")?.trimmingCharacters(in: .whitespaces)
            // A weak tag can survive a byte-level change. Include the date in
            // both the range check and the disk key when the server supplies it.
            if tag.hasPrefix("W/"), let modified, !modified.isEmpty {
                validator = tag + "\n" + modified
            } else {
                validator = tag.isEmpty ? (modified ?? "") : tag
            }
            if let version, version.total != total || version.validator != validator { return false }
            data.reserveCapacity(expected)
            return true
        }
    }

    // Cancellation, wall-clock timeout and URLSession delegate callbacks can
    // race. Only the path that removes a pending entry resumes its continuation.
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var stopped = false
    private var received: Int64 = 0
    var downloaded: Int64 { lock.withLock { received } }

    func start(_ task: URLSessionDataTask, offset: Int64, length: Int64, version: VideoFileVersion?, timeout: TimeInterval,
               continuation: CheckedContinuation<VideoReply, Error>) {
        let id = task.taskIdentifier
        lock.lock()
        guard !stopped, !Task.isCancelled else {
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        pending[id] = Pending(task: task, offset: offset, length: length, version: version, continuation: continuation)
        lock.unlock()
        // URLRequest's timeout alone can be extended by a trickle of bytes.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.fail(id, URLError(.timedOut))
        }
        task.resume()
    }

    func cancelAll() {
        lock.lock()
        stopped = true
        let active = pending
        pending.removeAll()
        lock.unlock()
        for job in active.values {
            job.task.cancel()
            job.continuation.resume(throwing: CancellationError())
        }
    }

    func fail(_ id: Int, _ error: Error) {
        guard let job = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
        job.task.cancel()
        job.continuation.resume(throwing: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        fail(task.taskIdentifier, URLError(.httpTooManyRedirects))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        let rejection: Error? = lock.withLock {
            guard let http = response as? HTTPURLResponse, let job = pending[id] else {
                return URLError(.badServerResponse)
            }
            if job.accept(http) { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                return VideoHTTP.AccessDenied(statusCode: http.statusCode)
            }
            return URLError(.badServerResponse)
        }
        completionHandler(rejection == nil ? .allow : .cancel)
        if let rejection { fail(id, rejection) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let failure: Error? = lock.withLock {
            guard let job = pending[id], job.expected > 0, data.count <= job.expected - job.data.count else {
                return URLError(.dataLengthExceedsMaximum)
            }
            received += Int64(data.count)
            if let version = job.version, !version.matches(data, at: job.offset + Int64(job.data.count)) {
                return VideoFileVersion.PrefixMismatch()
            }
            let previousCount = job.data.count
            job.data.append(data)
            if job.offset == 0, previousCount < 7, job.data.starts(with: "#EXTM3U".utf8) {
                return URLError(.badServerResponse)
            }
            return nil
        }
        if let failure { fail(id, failure) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        guard let job = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
        if let error {
            job.continuation.resume(throwing: error)
        } else if job.expected == 0 || job.data.count != job.expected {
            job.continuation.resume(throwing: URLError(.cannotDecodeRawData))
        } else {
            job.continuation.resume(returning: VideoReply(data: job.data, total: job.total,
                                                          mime: job.mime, validator: job.validator))
        }
    }
}
