import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

struct PhoneProvider: Identifiable, Codable {
    let id: String
    var label: String
    var model: String
    var configured = false
    var custom = false
    var baseUrl: String
    var serviceProtocol = "openai"
    var tasks: [String] = []

    static let new = PhoneProvider(id: "custom", label: "", model: "", custom: true, baseUrl: "")
    static let apple = PhoneProvider(id: "apple", label: "Apple Intelligence", model: "设备端模型", baseUrl: "")
    static let defaults = [
        PhoneProvider(id: "openai", label: "OpenAI", model: "gpt-4o-mini", baseUrl: "https://api.openai.com/v1"),
        PhoneProvider(id: "deepseek", label: "DeepSeek", model: "deepseek-chat", baseUrl: "https://api.deepseek.com/v1"),
        PhoneProvider(id: "gemini", label: "Gemini", model: "gemini-2.5-flash",
                      baseUrl: "https://generativelanguage.googleapis.com/v1beta/openai"),
        PhoneProvider(id: "anthropic", label: "Anthropic", model: "", baseUrl: "https://api.anthropic.com/v1",
                      serviceProtocol: "anthropic")
    ]
}

struct PhoneAIModel: Identifiable {
    let id: String
    let label: String
}

struct PhoneAIChange: Equatable {
    var action: String
    var provider: String?
    var label: String?
    var base_url: String?
    var api_key: String?
    var model: String?
    var tasks: [String]?
    var serviceProtocol: String?
}

struct PhoneAIConnection: Codable {
    var provider: PhoneProvider
    var key: String

    static var appleAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    func respond(_ prompt: String, image: Data? = nil) async throws -> String {
        if provider.id == "apple" {
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *), Self.appleAvailable, image == nil {
                do {
                    return try await LanguageModelSession().respond(to: prompt).content
                } catch {
                    try Task.checkCancellation()
                    throw BeachError("设备端模型未能完成请求，请缩短内容后重试。")
                }
            }
            #endif
            throw BeachError("设备端模型暂不可用，请检查 Apple Intelligence 设置。")
        }
        return try await AIEndpoint(connection: self).respond(prompt, image: image)
    }
}

// Keys and service assignments are one atomic, device-only Keychain item per Emby user.
enum PhoneAIStorage {
    #if canImport(Security)
    private static func query(_ namespace: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.beach.ai",
         kSecAttrAccount as String: namespace]
    }
    #endif

    static func read(_ namespace: String) throws -> [PhoneAIConnection] {
        #if canImport(Security)
        var request = query(namespace)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data,
              let values = try? JSONDecoder().decode([PhoneAIConnection].self, from: data) else {
            throw BeachError("无法读取 AI 配置，请解锁后重试。")
        }
        return values
        #else
        return []
        #endif
    }

    static func write(_ values: [PhoneAIConnection], namespace: String) throws {
        #if canImport(Security)
        if values.isEmpty { return try remove(namespace: namespace) }
        let attributes = [kSecValueData as String: try JSONEncoder().encode(values) as Any,
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as Any]
        var item = query(namespace)
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BeachError("无法保存 AI 配置，请检查钥匙串。") }
        #else
        throw BeachError("设备没有可用的钥匙串。")
        #endif
    }

    static func remove(namespace: String) throws {
        #if canImport(Security)
        let status = SecItemDelete(query(namespace) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BeachError("无法移除 AI 密钥。") }
        #endif
    }

    static func draft(_ change: PhoneAIChange, in saved: [PhoneAIConnection]) throws -> PhoneAIConnection {
        guard let id = change.provider else { throw BeachError("缺少模型服务。") }
        if id == PhoneProvider.apple.id {
            var apple = PhoneProvider.apple
            apple.tasks = (change.tasks ?? []).filter { $0 != "vision" }
            apple.configured = true
            return PhoneAIConnection(provider: apple, key: "")
        }
        let existing = saved.first(where: { $0.provider.id == id })
        var provider: PhoneProvider
        if id == "custom" {
            provider = PhoneProvider(id: UUID().uuidString, label: "", model: "", custom: true, baseUrl: "")
        } else if let known = existing?.provider ?? PhoneProvider.defaults.first(where: { $0.id == id }) {
            provider = known
        } else { throw BeachError("连接已移除。") }
        let base = change.base_url ?? provider.baseUrl
        let protocolName = change.serviceProtocol ?? provider.serviceProtocol
        var key = change.api_key ?? ""
        if key.isEmpty, base == provider.baseUrl, protocolName == provider.serviceProtocol {
            key = existing?.key ?? ""
        }
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BeachError("请为当前接口填写有效的 API Key。")
        }
        _ = try AIEndpoint.base(base)
        guard ["openai", "anthropic"].contains(protocolName) else { throw BeachError("不支持的模型协议。") }
        provider.serviceProtocol = protocolName
        provider.baseUrl = base
        provider.model = change.model ?? provider.model
        provider.tasks = change.tasks ?? provider.tasks
        if provider.custom {
            let label = change.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            provider.label = label.isEmpty ? URL(string: base)?.host ?? "自定义服务" : label
        }
        provider.configured = true
        return PhoneAIConnection(provider: provider, key: key)
    }
}

extension EmbyStore {
    func configureAI(_ change: PhoneAIChange) throws -> [PhoneProvider] {
        var saved = try PhoneAIStorage.read(namespace)
        if change.action == "save" {
            let entry = try PhoneAIStorage.draft(change, in: saved)
            saved.removeAll { $0.provider.id == entry.provider.id }
            for index in saved.indices {
                saved[index].provider.tasks.removeAll { entry.provider.tasks.contains($0) }
            }
            saved.append(entry)
            try PhoneAIStorage.write(saved, namespace: namespace)
        } else if change.action == "delete" {
            saved.removeAll { $0.provider.id == change.provider }
            try PhoneAIStorage.write(saved, namespace: namespace)
        }
        let providers = saved.map(\.provider)
        let available = PhoneProvider.defaults + (PhoneAIConnection.appleAvailable ? [.apple] : [])
        return providers + available.filter { candidate in !providers.contains { $0.id == candidate.id } }
    }
}

extension Peach {
    func configureAI(_ change: PhoneAIChange) async throws -> [PhoneProvider] {
        guard let emby else { throw BeachError("请先连接 Emby。") }
        return try await emby.configureAI(change)
    }

    private func aiDraft(_ change: PhoneAIChange) throws -> PhoneAIConnection {
        guard let emby else { throw BeachError("请先连接 Emby。") }
        return try PhoneAIStorage.draft(change, in: PhoneAIStorage.read(emby.namespace))
    }

    func availableAIModels(_ change: PhoneAIChange) async throws -> [PhoneAIModel] {
        try await AIEndpoint(connection: aiDraft(change)).models()
    }

    func testAIConnection(_ change: PhoneAIChange) async throws {
        _ = try await aiDraft(change).respond("Reply with OK.")
    }
}
