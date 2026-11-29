// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct RecordingDetailsView: View {
    @Bindable var model: RadioAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var recording = model.recording

        NavigationStack {
            List {
                Section("Session Recording") {
                    HStack {
                        Text("Status")
                        Spacer()
                        if recording.isRecording {
                            Label(formattedDuration(recording.recordingSeconds), systemImage: "record.circle.fill")
                                .foregroundStyle(.red)
                                .monospacedDigit()
                        } else if recording.isSaving {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Saving…")
                            }
                            .foregroundStyle(.secondary)
                        } else {
                            Text("Idle")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        Task { await model.toggleRecording() }
                    } label: {
                        Label(
                            recording.isRecording ? "Stop Recording" : "Start Recording",
                            systemImage: recording.isRecording ? "stop.circle.fill" : "record.circle"
                        )
                    }
                    .disabled(!model.state.phase.hasOpenSession && !recording.isRecording)
                    .tint(recording.isRecording ? .red : .accentColor)

                    if let message = recording.recordingMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let error = recording.recordingError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Export Folder") {
                    HStack {
                        Text("Destination")
                        Spacer()
                        Text(recording.recordingFolderName ?? "App Documents/Recordings")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Button("Choose Folder…") {
                        recording.showFolderPicker = true
                    }

                    if recording.recordingFolderName != nil {
                        Button("Clear Export Folder", role: .destructive) {
                            recording.clearExportFolder()
                        }
                    }

                    if !recording.failedExports.isEmpty {
                        Button("Retry Failed Exports (\(recording.failedExports.count))") {
                            Task { await recording.retryFailedExports() }
                        }
                    }
                }

                if let url = recording.lastRecordingURL {
                    Section("Latest Recording") {
                        ShareLink(item: url) {
                            Label("Share \(url.lastPathComponent)", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .navigationTitle("Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $recording.showFolderPicker) {
                RecordingFolderPicker { url in
                    recording.setExportFolder(url)
                }
            }
        }
    }

    private func formattedDuration(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
