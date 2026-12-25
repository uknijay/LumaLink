import Foundation
import Security

struct SavedDisplay: Codable {
    let receiverID: String
    let code: String
}

enum PairingStore {
    static func read<T: Decodable>(_ type: T.Type, account: String) -> T? {
        var query = item(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T, account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        var entry = item(account)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(entry as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        entry[kSecValueData as String] = data
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    static func forget(account: String) -> Bool {
        let status = SecItemDelete(item(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.lumalink.desktop.pairing",
            kSecAttrAccount as String: account
        ]
    }
}
