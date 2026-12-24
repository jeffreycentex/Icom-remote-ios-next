// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

/// Record, mute, volume and output device on one line. Short landscape screens split it in two.
struct AudioControlRow: View {
    enum Part { case all, recordAndMute, volumeAndOutput }

    @Bindable var model: RadioAppModel
    var part = Part.all
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            if part != .volumeAndOutput {
                recordButton
                Button { model.toggleReceiveMute() } label: {
                    Image(systemName: model.isReceiveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(model.isReceiveMuted ? .orange : theme.text)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.isReceiveMuted ? "Unmute Receive Audio" : "Mute Receive Audio")
            }
            if part != .recordAndMute {
                Slider(value: $model.receiveVolume, in: 0...1) { Text("Volume") }
                    .tint(theme.accent)

                AudioOutputPicker {
                    model.disarmForUIInteraction(reason: "Audio route picker opened")
                }
                .frame(width: 32, height: 32)
                .accessibilityLabel("Audio Output")
            }
        }
    }

    private var recordButton: some View {
        let recording = model.recording
        return Button {
            Task { await model.toggleRecording() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: recording.isRecording ? "stop.fill" : "record.circle")
                    .foregroundStyle(recording.isRecording ? .white : .red)
                Text(recording.isRecording ? Self.elapsed(recording.recordingSeconds) : recording.isSaving ? "Saving…" : "Record")
                    .monospacedDigit()
            }
        }
        .buttonStyle(ChipStyle(isOn: recording.isRecording, onColor: .red))
        .fixedSize()
        .disabled(recording.isSaving || (!recording.isRecording && !model.state.phase.hasOpenSession))
        .accessibilityLabel(recording.isRecording ? "Stop Recording" : "Record")
        .accessibilityValue(recording.isRecording ? Self.elapsed(recording.recordingSeconds) : "")
    }

    private static func elapsed(_ seconds: Int) -> String {
        seconds < 3600
            ? String(format: "%d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
    }
}
