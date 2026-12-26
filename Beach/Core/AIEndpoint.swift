import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class AITransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct AIEndpoint {
    let connection: PhoneAIConnection
    private var anthropic: Bool { connection.provider.serviceProtocol == "anthropic" }

    static func base(_ value: String) throws -> URL {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.host?.isEmpty == false,
              parts.query == nil, parts.fragment == nil, !value.contains("\\"),
              !parts.path.split(separator: "/").contains(".."), let url = parts.url
        else { throw BeachError("请填写不含凭据和查询参数的 HTTPS 基础地址。") }
        return url
    }

    func request(prompt: String?, image: Data? = nil) throws -> URLRequest {
        let path = prompt == nil ? "models" : (anthropic ? "messages" : "chat/completions")
        let url = try Self.base(connection.provider.baseUrl).appendingPathComponent(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if anthropic {
            request.setValue(connection.key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        }
        guard let prompt else { return request }
        guard !connection.provider.model.isEmpty else { throw BeachError("请选择模型。") }
        var message: [String: Any] = ["role": "user", "content": prompt]
        if let image {
            let mime: String
            if image.starts(with: [0xff, 0xd8]) { mime = "image/jpeg" }
            else if image.starts(with: [137,80,78,71]) { mime = "image/png" }
            else if image.dropFirst(8).starts(with: "WEBP".utf8) { mime = "image/webp" }
            else { throw BeachError("当前封面格式不支持图片标签。") }
            guard image.count <= 4_000_000 else { throw BeachError("封面过大，请改用文字标签。") }
            let encoded = image.base64EncodedString()
            let part: [String: Any] = anthropic
                ? ["type":"image","source":["type":"base64","media_type":mime,"data":encoded]]
                : ["type":"image_url","image_url":["url":"data:\(mime);base64,\(encoded)"]]
            message["content"] = [["type":"text","text":prompt],part]
        }
        var body: [String: Any] = ["model":connection.provider.model, "messages":[message]]
        if anthropic { body["max_tokens"] = 850 }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 45
        let session = URLSession(configuration: config, delegate: AITransport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let result: (Data, URLResponse)
        do { result = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw BeachError("无法连接模型服务，请检查网络和 HTTPS 地址。")
        }
        try Task.checkCancellation()
        let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            if status == 401 || status == 403 { throw BeachError("请检查 API Key 和模型权限。") }
            throw BeachError("模型服务请求失败（HTTP \(status)）。")
        }
        guard result.0.count < 4_000_000,
              let data = try? JSONSerialization.jsonObject(with: result.0) as? [String:Any]
        else { throw BeachError("模型响应无效，请检查接口和模型名称。") }
        return data
    }

    func models() async throws -> [PhoneAIModel] {
        let data = try await send(request(prompt: nil))
        let values = data["data"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return values.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            return PhoneAIModel(id: id, label: item["display_name"] as? String ?? id)
        }
    }

    func respond(_ prompt: String, image: Data?) async throws -> String {
        let data = try await send(request(prompt: prompt, image: image))
        let text: String?
        if anthropic {
            text = (data["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first
        } else {
            let choice = (data["choices"] as? [[String: Any]])?.first
            text = (choice?["message"] as? [String: Any])?["content"] as? String
        }
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            throw BeachError("模型没有返回文字，请检查模型是否支持当前任务。")
        }
        return String(value.prefix(4096))
    }
}
