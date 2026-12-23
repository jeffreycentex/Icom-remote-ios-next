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

    /// Returns an empty catalog only when nothing is stored. Throws when the item exists but can't be
    /// read (for example, the app was launched by Siri while the phone was locked), so that callers
    /// never mistake that for "no radios" and overwrite it.
    func loadCatalog() throws -> SavedConnectionCatalog {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return SavedConnectionCatalog()
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw ConnectionStoreError.keychainStatus(status)
        }

        if var catalog = try? JSONDecoder().decode(SavedConnectionCatalog.self, from: data) {
            let deduped = Self.deduplicated(catalog.profiles, preferredActiveID: catalog.activeProfileID)
            let changed = deduped.profiles.count != catalog.profiles.count
                || deduped.activeProfileID != catalog.activeProfileID
            catalog.profiles = deduped.profiles
            catalog.activeProfileID = deduped.activeProfileID
            if changed {
                try? saveCatalog(catalog)
            }
            return catalog
        }

        if let legacy = try? JSONDecoder().decode(SavedConnection.self, from: data) {
            if !legacy.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let migrated = SavedRadioProfile(connection: legacy)
                let catalog = SavedConnectionCatalog(
                    activeProfileID: migrated.id,
                    activeConnection: legacy,
                    profiles: [migrated]
                )
                try? saveCatalog(catalog)
                return catalog
            }
            return SavedConnectionCatalog(activeConnection: legacy)
        }

        // Written by a newer version, or damaged. Keep a copy before anything replaces it.
        try ConnectionStore(service: service, account: account + ".unreadable").write(data)
        return SavedConnectionCatalog()
    }

    static func deduplicated(
        _ profiles: [SavedRadioProfile],
        preferredActiveID: UUID?
    ) -> (profiles: [SavedRadioProfile], activeProfileID: UUID?) {
        var unique: [SavedRadioProfile] = []
        var remappedActiveID = preferredActiveID

        for entry in profiles {
            let trimmedHost = entry.connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else { continue }

            var normalized = entry
            normalized.connection.host = trimmedHost

            if let existingIdx = unique.firstIndex(where: { existing in
                existing.connection.profile == normalized.connection.profile
                    && existing.connection.host.caseInsensitiveCompare(trimmedHost) == .orderedSame
                    && existing.connection.username == normalized.connection.username
            }) {
                if entry.id == preferredActiveID {
                    unique[existingIdx].connection = normalized.connection
                    remappedActiveID = unique[existingIdx].id
                }
            } else {
                unique.append(normalized)
            }
        }

        if let activeID = remappedActiveID, !unique.contains(where: { $0.id == activeID }) {
            remappedActiveID = unique.first?.id
        } else if remappedActiveID == nil {
            remappedActiveID = unique.first?.id
        }

        return (unique, remappedActiveID)
    }

    func saveCatalog(_ catalog: SavedConnectionCatalog) throws {
        guard let data = try? JSONEncoder().encode(catalog) else {
            throw ConnectionStoreError.encodingFailed
        }
        try write(data)
    }

    private func write(_ data: Data) throws {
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
        try delete(account: account)
        try delete(account: account + ".unreadable")
    }

    private func delete(account: String) throws {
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
