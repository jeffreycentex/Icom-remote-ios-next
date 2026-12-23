// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Durable atomic JSON journal for saving and restoring transceiver settings across crashes/disconnects.
public struct RestoreStore: Sendable {
    public let url: URL

    public init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.url = base
                .appendingPathComponent("IcomRemoteIOS", isDirectory: true)
                .appendingPathComponent("restore.json", isDirectory: false)
        }
    }

    public func load() throws -> [String: Int] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            return [:]
        }
        do {
            return try JSONDecoder().decode([String: Int].self, from: data)
        } catch is DecodingError {
            // Set a corrupt journal aside; failing here would block every future connect.
            let aside = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: aside)
            try FileManager.default.moveItem(at: url, to: aside)
            return [:]
        }
    }

    public func originalUInt8(for key: String) throws -> UInt8? {
        let map = try load()
        guard let value = map[key], (0...255).contains(value) else {
            return nil
        }
        return UInt8(value)
    }

    public func record(_ value: UInt8?, for key: String) throws {
        if let value {
            try update([key: Int(value)])
        } else {
            try update([:], removing: [key])
        }
    }

    public func update(_ changes: [String: Int], removing keys: [String] = []) throws {
        var map = try load()
        for key in keys {
            map.removeValue(forKey: key)
        }
        for (key, value) in changes {
            map[key] = value
        }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)

        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        var renamed = false
        defer {
            if !renamed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let handle = try FileHandle(forWritingTo: tempURL)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true

        let dirFD = Darwin.open(directory.path, O_RDONLY)
        if dirFD >= 0 {
            defer { Darwin.close(dirFD) }
            if Darwin.fsync(dirFD) != 0 {
                let err = errno
                if err != EINVAL && err != ENOTSUP {
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
                }
            }
        }
    }
}
