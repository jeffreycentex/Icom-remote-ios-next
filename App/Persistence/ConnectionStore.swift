// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomProtocol
import Security

/// Saved radio connection profile persisted in the iOS Keychain.
struct SavedConnection: Codable, Equatable, Sendable {
    var host: String
    var username: String
    var password: String
    var profile: RadioProfile

    init(
        host: String = "",
        username: String = "",
        password: String = "",
        profile: RadioProfile = .ic7300mk2
    ) {
        self.host = host
        self.username = username
        self.password = password
        self.profile = profile
    }
}

enum ConnectionStoreError: Error, LocalizedError, Sendable {
    case encodingFailed
    case keychainStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Unable to encode connection settings."
        case .keychainStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        }
    }
}

/// Persists `SavedConnection` in a single Keychain generic-password item.
struct ConnectionStore: Sendable {
    private let service: String
    private let account: String

    init(
        service: String = "org.n5snt.IcomRemote.connection",
        account: String = "default"
    ) {
        self.service = service
        self.account = account
    }

    func load() -> SavedConnection? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(SavedConnection.self, from: data)
    }

    func save(_ connection: SavedConnection) throws {
        guard let data = try? JSONEncoder().encode(connection) else {
            throw ConnectionStoreError.encodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw ConnectionStoreError.keychainStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw ConnectionStoreError.keychainStatus(addStatus)
        }
    }

    func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ConnectionStoreError.keychainStatus(status)
        }
    }
}
