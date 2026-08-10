import Foundation
import Security

/// Minimal Keychain wrapper for the one secret this app holds: the API key.
///
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` is deliberate — the key is
/// readable to a background agent run after the first unlock following a reboot,
/// but never leaves the device and is excluded from encrypted backups.
public enum Keychain {
    public enum KeychainError: Error, LocalizedError, Equatable {
        case unexpectedStatus(OSStatus)
        case notUTF8

        public var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
                return "Keychain error: \(message)"
            case .notUTF8:
                return "Keychain returned data that is not valid UTF-8."
            }
        }
    }

    private static let service = "com.example.cowork.credentials"

    public static let apiKeyAccount = "anthropic-api-key"

    public static func set(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else { throw KeychainError.notUTF8 }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }

        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var insert = query
        insert.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    public static func get(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = item as? Data else { return nil }
        guard let string = String(data: data, encoding: .utf8) else { throw KeychainError.notUTF8 }
        return string
    }

    @discardableResult
    public static func delete(account: String) throws -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        return true
    }
}

/// Reads and writes the Anthropic API key.
///
/// Kept as its own type so nothing else in the app has to know the account name,
/// and so the key has exactly one place it can be logged from — which is nowhere.
public struct APIKeyStore: Sendable {
    public init() {}

    public func load() throws -> String? {
        try Keychain.get(account: Keychain.apiKeyAccount)
    }

    public func save(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try Keychain.delete(account: Keychain.apiKeyAccount)
        } else {
            try Keychain.set(trimmed, account: Keychain.apiKeyAccount)
        }
    }

    public func clear() throws {
        try Keychain.delete(account: Keychain.apiKeyAccount)
    }

    public var hasKey: Bool {
        ((try? load()) ?? nil)?.isEmpty == false
    }

    /// Shows enough of the key to recognise it, and no more.
    public func maskedDescription() -> String? {
        guard let key = ((try? load()) ?? nil), !key.isEmpty else { return nil }
        guard key.count > 12 else { return String(repeating: "•", count: key.count) }
        return "\(key.prefix(8))…\(key.suffix(4))"
    }
}
