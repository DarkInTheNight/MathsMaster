import Foundation
import Security

/// Minimal Keychain wrapper for the server token. The token never goes into UserDefaults, the library folder
/// (which syncs through iCloud), logs or the repo.
struct KeychainStore: Sendable {
    let service: String

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)
        var errorDescription: String? { "The Keychain refused the request (code \(statusCode))." }
        private var statusCode: Int32 { if case .status(let s) = self { return s } else { return 0 } }
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.status(update) }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
