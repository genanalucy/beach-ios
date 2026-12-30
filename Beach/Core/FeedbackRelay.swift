import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct FeedbackSubmission: Encodable {
    let id: UUID
    let kind: String
    let title: String
    let body: String
    let appVersion: String
    let systemVersion: String
    let attachmentCount: Int

    init(id: UUID, kind: IssueFeedback.Kind, feedback: IssueFeedback, appVersion: String,
         systemVersion: String, attachmentCount: Int) throws {
        guard !feedback.title.isEmpty, feedback.title.unicodeScalars.count <= 150,
              appVersion.unicodeScalars.count <= 100, systemVersion.unicodeScalars.count <= 100,
              (0...FeedbackArchive.mediaCountLimit).contains(attachmentCount),
              !feedback.details.isEmpty || attachmentCount > 0 else { throw BeachError("请检查反馈内容和附件。") }
        guard feedback.details.unicodeScalars.count <= 10_000 else { throw BeachError("反馈描述不能超过 10000 个字符。") }
        self.id = id
        self.kind = kind == .problem ? "problem" : "suggestion"
        title = feedback.title
        body = feedback.details
        self.appVersion = appVersion
        self.systemVersion = systemVersion
        self.attachmentCount = attachmentCount
    }
}

struct FeedbackRelay {
    typealias SendRequest = (URLRequest, Data) async throws -> (Int, Data)
    let origin: URL
    private let send: SendRequest

    static let configured = FeedbackRelay(Bundle.main.object(forInfoDictionaryKey: "BeachFeedbackURL") as? String)

    init?(_ value: String?, send: @escaping SendRequest = sendRequest) {
        guard let value, !value.contains("\\"), let parts = URLComponents(string: value),
              parts.scheme == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else { return nil }
        origin = url
        self.send = send
    }

    private struct Receipt: Decodable { let number: Int }
    private struct Failure: Decodable { let error: String }
    private struct Reply: Encodable { let requestId: UUID; let body: String }

    func submit(_ issue: FeedbackSubmission, archive: Data?, key: String,
                uncertain: @MainActor () -> Void = {}) async throws -> Int {
        guard (issue.attachmentCount > 0) == (archive != nil) else { throw BeachError("所选附件与反馈包不一致。") }
        if let archive {
            guard !archive.isEmpty, archive.count <= 25_000_000 else { throw BeachError("请检查反馈包大小。") }
            _ = try await write("v1/attachments/\(issue.id.uuidString.lowercased())", key: key,
                                data: archive, uploading: true)
        }
        try Task.checkCancellation()
        do {
            let response = try await write("v1/issues", key: key, data: JSONEncoder().encode(issue))
            return try receipt(response)
        } catch let error as BeachError {
            // The relay may have created the issue even if the receipt was lost.
            // Retain the UUID for the existing public marker lookup in that case.
            if error.status == nil || error.status == 409 || (error.status ?? 0) >= 500 {
                await uncertain()
            }
            throw error
        }
    }

    func comment(id: UUID, number: Int, requestID: UUID, body: String, key: String) async throws {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 4000 else { throw BeachError("请填写 1 至 4000 个字符。") }
        let data = try JSONEncoder().encode(Reply(requestId: requestID, body: text))
        let sent = try await write("v1/issues/\(id.uuidString.lowercased())/comments", key: key, data: data)
        guard try receipt(sent) == number else { throw BeachError("反馈编号不匹配，请刷新后核对。") }
    }

    private func receipt(_ data: Data) throws -> Int {
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.number > 0 else {
            throw BeachError("未收到有效反馈编号，请保留内容重试。")
        }
        return receipt.number
    }

    private func write(_ path: String, key: String, data: Data, uploading: Bool = false) async throws -> Data {
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw BeachError("本机反馈凭证无效。") }
        var request = URLRequest(url: origin.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: uploading ? 120 : 35)
        request.httpMethod = uploading ? "PUT" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(uploading ? "application/zip" : "application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        let (status, result): (Int, Data)
        do {
            (status, result) = try await send(request, data)
        } catch {
            DiagnosticLog.shared.record(.error, module: .feedback, message: "feedback request failed path=/\(path)")
            throw BeachError("未收到反馈服务的确认，请保持内容不变，稍后重试。")
        }
        guard status == 200 || status == 201 || (uploading && status == 204) else {
            DiagnosticLog.shared.record(.error, module: .feedback, message: "feedback HTTP failure path=/\(path) status=\(status)")
            if status == 429 { throw BeachError("提交过于频繁，请稍后再试。", status: status) }
            if status == 409 { throw BeachError("这次提交尚未确认，请稍后重试或查看「我的反馈」。", status: status) }
            if let message = try? JSONDecoder().decode(Failure.self, from: result).error,
               !message.isEmpty, message.count <= 160, !message.contains(key) {
                throw BeachError(message, status: status)
            }
            throw BeachError("反馈服务暂时不可用，请稍后重试。", status: status)
        }
        DiagnosticLog.shared.record(module: .feedback, message: "feedback success path=/\(path)")
        return result
    }

    private static func sendRequest(_ request: URLRequest, data: Data) async throws -> (Int, Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (result, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw URLError(.badServerResponse) }
        return (http.statusCode, result)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
