// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomAudio
import Observation

/// Coordinates WAV recording, duration tracking, and optional export to a user-selected folder.
@Observable
@MainActor
final class RecordingCoordinator {
    private static let bookmarkDefaultsKey = "icom.recording.folderBookmark"
    private static let failedExportsDefaultsKey = "icom.recording.failedExportFilenames"

    private let recorder = WAVRecorder()
    private let defaults: UserDefaults

    private(set) var isRecording: Bool = false
    private(set) var isSaving: Bool = false
    private(set) var recordingSeconds: Int = 0
    private(set) var recordingStartDate: Date?
    private(set) var recordingMessage: String?
    private(set) var recordingError: String?
    private(set) var recordingFolderName: String?
    var showFolderPicker: Bool = false
    /// The file being written or finalized.
    private(set) var activeRecordingURL: URL?
    private(set) var failedExports: [URL] = []

    @ObservationIgnored private var folderBookmark: Data?
    @ObservationIgnored nonisolated private let taskHolder = CoordinatorTaskHolder()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.data(forKey: Self.bookmarkDefaultsKey) {
            self.folderBookmark = saved
            self.recordingFolderName = RecordingFiles.folderName(from: saved)
        }
        loadPersistedFailedExports()
        startMonitoringFailures()
    }

    deinit {
        taskHolder.cancelAll()
    }

    nonisolated func enqueue(_ pcm: Data) {
        recorder.enqueue(pcm)
    }

    /// Closes the file without touching main-actor state, for use while the main thread is blocked.
    nonisolated func finalizeForTermination() async {
        _ = try? await recorder.stop()
    }

    func start(frequencyHz: UInt64, mode: String) async {
        guard !isRecording, !isSaving else { return }
        recordingError = nil
        recordingMessage = nil

        do {
            let url = try RecordingFiles.localURL(frequencyHz: frequencyHz, mode: mode)
            try await recorder.start(at: url)
            activeRecordingURL = url
            isRecording = true
            recordingSeconds = 0
            recordingStartDate = .now
            recordingMessage = "Recording \(url.lastPathComponent)"
            startDurationTimer()
        } catch {
            isRecording = false
            recordingStartDate = nil
            recordingError = error.localizedDescription
        }
    }

    func stop() async {
        guard isRecording else { return }
        isRecording = false
        taskHolder.cancelTimer()
        recordingStartDate = nil
        isSaving = true
        defer {
            isSaving = false
            activeRecordingURL = nil
        }

        do {
            guard let result = try await recorder.stop() else {
                recordingMessage = nil
                return
            }
            let durationText = Self.formatDuration(result.duration)
            if let bookmark = folderBookmark {
                do {
                    let exported = try await RecordingFiles.copyToSelectedFolder(local: result.url, bookmark: bookmark)
                    recordingMessage = "Saved \(exported.lastPathComponent) (\(durationText))"
                } catch {
                    failedExports.append(result.url)
                    persistFailedExports()
                    recordingMessage = "Saved locally (\(durationText)); export pending"
                    recordingError = error.localizedDescription
                }
            } else {
                recordingMessage = "Saved \(result.url.lastPathComponent) (\(durationText))"
            }
        } catch {
            recordingError = error.localizedDescription
        }
    }

    func setExportFolder(_ url: URL) {
        do {
            let data = try RecordingFiles.bookmark(for: url)
            folderBookmark = data
            defaults.set(data, forKey: Self.bookmarkDefaultsKey)
            recordingFolderName = RecordingFiles.folderName(from: data) ?? url.lastPathComponent
            recordingError = nil
            if !failedExports.isEmpty {
                Task { await retryFailedExports() }
            }
        } catch {
            recordingError = error.localizedDescription
        }
    }

    func clearExportFolder() {
        folderBookmark = nil
        defaults.removeObject(forKey: Self.bookmarkDefaultsKey)
        recordingFolderName = nil
    }

    func retryFailedExports() async {
        guard let bookmark = folderBookmark, !failedExports.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }

        var remaining: [URL] = []
        var exportedCount = 0
        var lastError: String?

        for localURL in failedExports {
            do {
                _ = try await RecordingFiles.copyToSelectedFolder(local: localURL, bookmark: bookmark)
                exportedCount += 1
            } catch {
                remaining.append(localURL)
                lastError = error.localizedDescription
            }
        }

        failedExports = remaining
        persistFailedExports()
        recordingError = lastError
        if exportedCount > 0 && remaining.isEmpty {
            recordingMessage = "Exported \(exportedCount) recording(s) to \(recordingFolderName ?? "folder")"
        }
    }

    func delete(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        failedExports.removeAll { $0.lastPathComponent == url.lastPathComponent }
        persistFailedExports()
    }

    private func loadPersistedFailedExports() {
        guard let filenames = defaults.stringArray(forKey: Self.failedExportsDefaultsKey),
              !filenames.isEmpty,
              let dir = try? RecordingFiles.recordingsDirectory()
        else {
            return
        }
        let existing = filenames
            .map { dir.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        failedExports = existing
        if existing.count != filenames.count {
            persistFailedExports()
        }
    }

    private func persistFailedExports() {
        if failedExports.isEmpty {
            defaults.removeObject(forKey: Self.failedExportsDefaultsKey)
        } else {
            defaults.set(failedExports.map(\.lastPathComponent), forKey: Self.failedExportsDefaultsKey)
        }
    }

    private func startDurationTimer() {
        taskHolder.setTimer(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isRecording else { return }
                if let start = self.recordingStartDate {
                    self.recordingSeconds = max(0, Int(Date.now.timeIntervalSince(start)))
                }
            }
        })
    }

    private func startMonitoringFailures() {
        let stream = recorder.failures
        taskHolder.setMonitor(Task { [weak self] in
            for await failure in stream {
                guard !Task.isCancelled, let self else { return }
                self.recordingError = failure.message
                if self.isRecording {
                    await self.stop()
                }
            }
        })
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

private final class CoordinatorTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var timerTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    func setTimer(_ task: Task<Void, Never>) {
        lock.withLock {
            timerTask?.cancel()
            timerTask = task
        }
    }

    func cancelTimer() {
        lock.withLock {
            timerTask?.cancel()
            timerTask = nil
        }
    }

    func setMonitor(_ task: Task<Void, Never>) {
        lock.withLock {
            monitorTask?.cancel()
            monitorTask = task
        }
    }

    func cancelAll() {
        lock.withLock {
            timerTask?.cancel()
            timerTask = nil
            monitorTask?.cancel()
            monitorTask = nil
        }
    }
}
