// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomProtocol
import Security

/// Saved radio connection credentials persisted in the iOS Keychain.
struct SavedConnection: Codable, Equatable, Sendable {
    var name: String
    var host: String
    var username: String
    var password: String
    var profile: RadioProfile

    init(
        name: String = "",
        host: String = "",
        username: String = "",
        password: String = "",
        profile: RadioProfile = .ic7300mk2
    ) {
        self.name = name
        self.host = host
        self.username = username
        self.password = password
        self.profile = profile
    }

    var displayTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let hostTrimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostTrimmed.isEmpty ? profile.name : "\(profile.name) (\(hostTrimmed))"
    }

    private enum CodingKeys: String, CodingKey {
        case name, host, username, password, profile
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.host = try container.decode(String.self, forKey: .host)
        self.username = try container.decode(String.self, forKey: .username)
        self.password = try container.decode(String.self, forKey: .password)
        self.profile = try container.decode(RadioProfile.self, forKey: .profile)
    }
}

/// Named saved radio entry for one-tap rig switching.
struct SavedRadioProfile: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var connection: SavedConnection

    init(id: UUID = UUID(), connection: SavedConnection) {
        self.id = id
        self.connection = connection
    }

    var displayTitle: String {
        connection.displayTitle
    }
}

struct SavedConnectionCatalog: Codable, Equatable, Sendable {
    var activeProfileID: UUID?
    var activeConnection: SavedConnection
    var profiles: [SavedRadioProfile]

    init(
        activeProfileID: UUID? = nil,
        activeConnection: SavedConnection = SavedConnection(),
        profiles: [SavedRadioProfile] = []
    ) {
        self.activeProfileID = activeProfileID
        self.activeConnection = activeConnection
        self.profiles = profiles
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

/// Persists both the active connection and named radio profiles in the iOS Keychain,
/// automatically migrating legacy single-connection entries.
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

    func loadCatalog() -> SavedConnectionCatalog {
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
            return SavedConnectionCatalog()
        }

        if let catalog = try? JSONDecoder().decode(SavedConnectionCatalog.self, from: data) {
            return catalog
        }

        if let legacy = try? JSONDecoder().decode(SavedConnection.self, from: data) {
            if !legacy.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let migrated = SavedRadioProfile(connection: legacy)
                return SavedConnectionCatalog(
                    activeProfileID: migrated.id,
                    activeConnection: legacy,
                    profiles: [migrated]
                )
            }
            return SavedConnectionCatalog(activeConnection: legacy)
        }

        return SavedConnectionCatalog()
    }

    func saveCatalog(_ catalog: SavedConnectionCatalog) throws {
        guard let data = try? JSONEncoder().encode(catalog) else {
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
