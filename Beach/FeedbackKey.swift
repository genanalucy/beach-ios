import Foundation
import Security

/// Scope the local reply proof to both the relay and the individual issue.
struct FeedbackKey {
    let id: UUID
    let origin: URL

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.beach.feedback.\(origin.absoluteString)",
         kSecAttrAccount as String: id.uuidString]
    }

    func read() throws -> String? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data,
              let key = String(data: bytes, encoding: .utf8) else { throw BeachError("无法读取本机反馈凭证。") }
        return key
    }

    func getOrCreate() throws -> String {
        if let key = try read() { return key }
        let key = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        var attributes = query
        attributes[kSecValueData as String] = Data(key.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw BeachError("无法在此设备保存反馈凭证。")
        }
        return key
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BeachError("无法移除本机反馈凭证。")
        }
    }
}
