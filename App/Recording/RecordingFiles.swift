// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomProtocol

enum RecordingFileError: Error, LocalizedError, Sendable {
    case documentsDirectoryUnavailable
    case bookmarkAccessDenied
    case bookmarkStaleOrInvalid
    case coordinationFailed(String)

    var errorDescription: String? {
        switch self {
        case .documentsDirectoryUnavailable:
            return "App documents directory is unavailable."
        case .bookmarkAccessDenied:
            return "Unable to access the selected export folder."
        case .bookmarkStaleOrInvalid:
            return "Selected export folder permission expired. Please choose the folder again."
        case .coordinationFailed(let message):
            return "File export failed: \(message)"
        }
    }
}

/// Background file and security-scoped bookmark utilities for WAV recordings.
enum RecordingFiles: Sendable {
    static func recordingsDirectory() throws -> URL {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw RecordingFileError.documentsDirectoryUnavailable
        }
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func localURL(frequencyHz: UInt64, mode: String, date: Date = .now) throws -> URL {
        let dir = try recordingsDirectory()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)

        let freqPart = frequencyHz > 0 ? "\(FrequencyInput.kilohertz(frequencyHz))kHz" : "unknown"
        let modePart = mode
            .uppercased()
            .replacingOccurrences(of: "[^A-Z0-9_-]", with: "", options: .regularExpression)
        let resolvedMode = modePart.isEmpty ? "RX" : modePart

        let base = "icom-\(freqPart)-\(resolvedMode)-\(stamp)"
        var candidate = dir.appendingPathComponent("\(base).wav")
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base)-\(counter).wav")
            counter += 1
        }
        return candidate
    }

    static func bookmark(for folderURL: URL) throws -> Data {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }
        return try folderURL.bookmarkData(
            options: [.minimalBookmark],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    static func folderName(from bookmark: Data) -> String? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }

    static func copyToSelectedFolder(local: URL, bookmark: Data) async throws -> URL {
        try await Task.detached(priority: .utility) {
            var isStale = false
            let folderURL: URL
            do {
                folderURL = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
            } catch {
                throw RecordingFileError.bookmarkStaleOrInvalid
            }

            guard folderURL.startAccessingSecurityScopedResource() else {
                throw RecordingFileError.bookmarkAccessDenied
            }
            defer { folderURL.stopAccessingSecurityScopedResource() }

            let desiredURL = uniqueDestinationURL(in: folderURL, preferredName: local.lastPathComponent)
            var coordinatorError: NSError?
            var copyError: (any Error)?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(
                writingItemAt: desiredURL,
                options: .forReplacing,
                error: &coordinatorError
            ) { targetURL in
                do {
                    if FileManager.default.fileExists(atPath: targetURL.path) {
                        try FileManager.default.removeItem(at: targetURL)
                    }
                    try FileManager.default.copyItem(at: local, to: targetURL)
                } catch {
                    copyError = error
                }
            }

            if let coordinatorError {
                throw RecordingFileError.coordinationFailed(coordinatorError.localizedDescription)
            }
            if let copyError {
                throw RecordingFileError.coordinationFailed(copyError.localizedDescription)
            }
            return desiredURL
        }.value
    }

    private static func uniqueDestinationURL(in folder: URL, preferredName: String) -> URL {
        let initial = folder.appendingPathComponent(preferredName)
        if !FileManager.default.fileExists(atPath: initial.path) {
            return initial
        }
        let stem = initial.deletingPathExtension().lastPathComponent
        let ext = initial.pathExtension
        var index = 1
        while true {
            let name = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }
}
