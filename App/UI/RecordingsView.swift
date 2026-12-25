// SPDX-License-Identifier: GPL-3.0-or-later
import AVFAudio
import Observation
import SwiftUI
import UIKit

/// The recordings in Documents/Recordings, newest first, with the export folder below.
/// Tap to play or pause, swipe to delete. The radio is muted and PTT locked during playback.
struct RecordingsView: View {
    @Bindable var model: RadioAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var items: [RecordingItem] = []
    @State private var loadError: String?
    @State private var hasLoaded = false
    @State private var pendingDelete: RecordingItem?
    @State private var player = RecordingPlayer()

    var body: some View {
        @Bindable var recording = model.recording

        NavigationStack {
            List {
                if let message = player.errorMessage ?? loadError ?? recording.recordingError {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                Section {
                    if hasLoaded && items.isEmpty {
                        Text("No recordings yet. Tap Record on the main screen while connected.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        let isActive = item.name == recording.activeRecordingURL?.lastPathComponent
                        RecordingRow(
                            item: item,
                            isActive: isActive,
                            isPlaying: player.isPlaying && player.currentURL == item.url,
                            toggle: { Task { await toggle(item) } }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !isActive {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    pendingDelete = item
                                }
                            }
                        }
                    }
                } footer: {
                    if let message = recording.recordingMessage {
                        Text(message)
                    }
                }

                Section {
                    LabeledContent("Folder", value: recording.recordingFolderName ?? "None")
                    Button("Choose Folder…") { recording.showFolderPicker = true }
                    if recording.recordingFolderName != nil {
                        Button("Clear Export Folder", role: .destructive) { recording.clearExportFolder() }
                    }
                    if !recording.failedExports.isEmpty {
                        Button("Retry Failed Exports (\(recording.failedExports.count))") {
                            Task { await recording.retryFailedExports() }
                        }
                    }
                } header: {
                    Text("Export Folder")
                } footer: {
                    Text("Recordings are kept in the app, and in Files under On My \(UIDevice.current.model). New ones are also copied to the folder you choose.")
                }
            }
            .navigationTitle("Recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: recording.activeRecordingURL) { await reload() }
            .refreshable { await reload() }
            .onChange(of: player.isPlaying) { _, playing in
                if !playing { Task { await model.endRecordingPlayback() } }
            }
            .onDisappear {
                player.stop()
                Task { await model.endRecordingPlayback() }
            }
            .confirmationDialog(
                "Delete this recording?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { item in
                Button("Delete", role: .destructive) { delete(item) }
                Button("Cancel", role: .cancel) {}
            } message: { item in
                Text(item.name)
            }
            .sheet(isPresented: $recording.showFolderPicker) {
                RecordingFolderPicker { url in
                    recording.setExportFolder(url)
                }
            }
        }
    }

    private func toggle(_ item: RecordingItem) async {
        if player.isPlaying && player.currentURL == item.url {
            player.pause()
            return
        }
        await model.beginRecordingPlayback()
        if !player.play(item.url) { await model.endRecordingPlayback() }
    }

    private func reload() async {
        let result = await Task.detached(priority: .userInitiated) { RecordingLibrary.load() }.value
        switch result {
        case .success(let loaded):
            items = loaded
            loadError = nil
        case .failure(let error):
            items = []
            loadError = "Couldn't read the recordings folder: \(error.localizedDescription)"
        }
        hasLoaded = true
    }

    private func delete(_ item: RecordingItem) {
        if player.currentURL == item.url { player.stop() }
        do {
            try model.recording.delete(item.url)
            items.removeAll { $0.id == item.id }
        } catch {
            loadError = "Couldn't delete \(item.name): \(error.localizedDescription)"
        }
    }
}

// MARK: - Row

private struct RecordingRow: View {
    let item: RecordingItem
    let isActive: Bool
    let isPlaying: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    Image(systemName: icon)
                        .font(.title2)
                        .foregroundStyle(isActive ? Color.red : Color.accentColor)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.subheadline)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Text(detail)
                            .font(.caption.monospacedDigit())
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .tint(Color.primary)
            .disabled(isActive)
            .accessibilityLabel(item.name)
            .accessibilityValue(detail)
            .accessibilityHint(isActive ? "Recording in progress" : (isPlaying ? "Double-tap to pause" : "Double-tap to play"))

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(isActive)
            .accessibilityLabel("Share \(item.name)")
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        if isActive { return "record.circle" }
        return isPlaying ? "pause.circle.fill" : "play.circle.fill"
    }

    private var detail: String {
        var parts: [String] = [item.date.formatted(date: .abbreviated, time: .shortened)]
        if isActive {
            parts.append("Recording…")
        } else if let seconds = item.durationSeconds {
            parts.append(Self.durationText(seconds))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        return parts.joined(separator: " · ")
    }

    /// "4:05" or "1:02:03".
    private static func durationText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

// MARK: - Model

struct RecordingItem: Identifiable, Sendable, Equatable {
    var url: URL
    var name: String
    var date: Date
    var size: Int64
    /// nil if the file can't be read as audio.
    var durationSeconds: Double?
    var id: String { url.path }
}

enum RecordingLibrary {
    /// Reads the recordings directory, newest first. Blocking; call off the
    /// main actor.
    static func load() -> Result<[RecordingItem], any Error> {
        do {
            let directory = try RecordingFiles.recordingsDirectory()
            let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            let urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
            var items: [RecordingItem] = []
            for url in urls where url.pathExtension.lowercased() == "wav" {
                let values = try? url.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile ?? true else { continue }
                let date = values?.creationDate ?? values?.contentModificationDate ?? .distantPast
                let size = Int64(values?.fileSize ?? 0)
                items.append(RecordingItem(
                    url: url,
                    name: url.lastPathComponent,
                    date: date,
                    size: size,
                    durationSeconds: duration(of: url)
                ))
            }
            items.sort { $0.date > $1.date }
            return .success(items)
        } catch {
            return .failure(error)
        }
    }

    static func duration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let rate = file.fileFormat.sampleRate
        guard rate > 0 else { return nil }
        return Double(file.length) / rate
    }
}

// MARK: - Player

/// Plays one file at a time. The caller prepares the shared audio session.
@MainActor
@Observable
private final class RecordingPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var currentURL: URL?
    private(set) var isPlaying = false
    private(set) var errorMessage: String?

    @ObservationIgnored private var player: AVAudioPlayer?

    /// Starts `url`, or resumes it if it is paused.
    func play(_ url: URL) -> Bool {
        errorMessage = nil
        do {
            if player == nil || currentURL != url {
                stop()
                let newPlayer = try AVAudioPlayer(contentsOf: url)
                newPlayer.delegate = self
                player = newPlayer
                currentURL = url
            }
            isPlaying = player?.play() ?? false
            if !isPlaying { errorMessage = "Couldn't play \(url.lastPathComponent)." }
        } catch {
            errorMessage = "Couldn't open \(url.lastPathComponent): \(error.localizedDescription)"
        }
        return isPlaying
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func stop() {
        player?.stop()
        player = nil
        currentURL = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, ObjectIdentifier(current) == finished else { return }
            self.stop()
        }
    }
}
