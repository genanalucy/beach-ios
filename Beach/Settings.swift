import Security
import SwiftUI

enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "Beach",
         kSecAttrAccount as String: account]
    }

    static func accounts() throws -> EmbyAccounts {
        if let list = try read("emby-profiles-v1", as: EmbyAccounts.self) { return list }
        var list = EmbyAccounts()
        if let old = try read("emby-mobile", as: EmbyAccount.self) {
            list.select(old)
            try save(list)
            try? store(nil as EmbyAccount?, account: "emby-mobile")
        }
        return list
    }

    static func save(_ list: EmbyAccounts) throws {
        try store(list, account: "emby-profiles-v1")
    }

    private static func read<T: Decodable>(_ account: String, as type: T.Type) throws -> T? {
        var attributes = query(account)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw BeachError("无法读取钥匙串，请解锁 iPhone 再试。")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func store<T: Encodable>(_ connection: T?, account: String) throws {
        let query = query(account)
        guard let connection else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw BeachError("无法删除此连接。")
            }
            return
        }
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(connection),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BeachError("无法将访问口令存入钥匙串。") }
    }
}
