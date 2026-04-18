import Foundation
import Security

/// Keychain-backed store for VNC passwords.
///
/// Passwords are keyed by the bookmark's `UUID`. Stored with
/// `kSecAttrAccessibleAfterFirstUnlock` so a reconnect after the app is
/// woken from suspension in the background can read them without the user
/// re-unlocking the device.
public struct CredentialStore: Sendable {
    public enum StoreError: Error, Sendable {
        case unexpectedStatus(OSStatus)
        case invalidUTF8
    }

    public let service: String

    public init(service: String = "dev.local.VNCClient.credentials") {
        self.service = service
    }

    public func savePassword(_ password: String, for bookmarkID: UUID) throws {
        guard let data = password.data(using: .utf8) else { throw StoreError.invalidUTF8 }

        let account = bookmarkID.uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw StoreError.unexpectedStatus(addStatus)
            }
        default:
            throw StoreError.unexpectedStatus(updateStatus)
        }
    }

    public func loadPassword(for bookmarkID: UUID) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: bookmarkID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
                throw StoreError.invalidUTF8
            }
            return password
        case errSecItemNotFound:
            return nil
        default:
            throw StoreError.unexpectedStatus(status)
        }
    }

    public func deletePassword(for bookmarkID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: bookmarkID.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError.unexpectedStatus(status)
        }
    }
}
