// SPDX-License-Identifier: GPL-3.0-or-later
import IcomAudio
import IcomProtocol
import SwiftUI

struct ConnectionSettingsView: View {
    @Bindable var model: RadioAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: SavedConnection
    @State private var statusFeedback: String?
    @State private var showingRecordingDetails = false

    init(model: RadioAppModel) {
        self.model = model
        self._draft = State(initialValue: model.savedConnection)
    }

    private var usernameIssue: String? {
        draft.username.isEmpty ? nil : RadioConnectionConfig.credentialValidationIssue(for: draft.username)
    }

    private var passwordIssue: String? {
        draft.password.isEmpty ? nil : RadioConnectionConfig.credentialValidationIssue(for: draft.password)
    }

    private var credentialsValid: Bool {
        !draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.username.isEmpty
            && !draft.password.isEmpty
            && usernameIssue == nil
            && passwordIssue == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Radio & Network") {
                    Picker("Profile", selection: $draft.profile) {
                        ForEach(RadioProfile.allCases, id: \.self) { profile in
                            Text(profile.name).tag(profile)
                        }
                    }

                    TextField("Host or IP address", text: $draft.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("Username", text: $draft.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let usernameIssue {
                        Text(usernameIssue)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    SecureField("Password", text: $draft.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let passwordIssue {
                        Text(passwordIssue)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack {
                        Button("Save") {
                            do {
                                try model.saveCredentials(draft)
                                statusFeedback = "Saved in Keychain."
                            } catch {
                                statusFeedback = error.localizedDescription
                            }
                        }
                        Spacer()
                        Button("Connect") {
                            Task {
                                await model.connect(using: draft)
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!credentialsValid)
                    }

                    Button("Clear Saved Credentials", role: .destructive) {
                        do {
                            try model.clearSavedCredentials()
                            draft = model.savedConnection
                            statusFeedback = "Credentials cleared."
                        } catch {
                            statusFeedback = error.localizedDescription
                        }
                    }

                    if let statusFeedback {
                        Text(statusFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if draft.profile == .ic705 || model.savedConnection.profile == .ic705 {
                    Section("IC-705 Supply") {
                        Picker("Power Source", selection: $model.ic705PowerSource) {
                            ForEach(IC705PowerSource.allCases, id: \.self) { source in
                                Text(source.title).tag(source)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section("Modulation Paths") {
                    Toggle("Manage DATA MOD", isOn: Binding(
                        get: { model.state.managesDataMod },
                        set: { enabled in
                            Task { await model.setModulationManagement(.data, enabled: enabled) }
                        }
                    ))
                    HStack {
                        Text("DATA MOD Source")
                        Spacer()
                        Text(model.savedConnection.profile.sourceName(for: model.state.dataModSource))
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Manage DATA OFF MOD", isOn: Binding(
                        get: { model.state.managesVoiceMod },
                        set: { enabled in
                            Task { await model.setModulationManagement(.voice, enabled: enabled) }
                        }
                    ))
                    HStack {
                        Text("DATA OFF MOD Source")
                        Spacer()
                        Text(model.savedConnection.profile.sourceName(for: model.state.voiceModSource))
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Advanced") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("TX Mic Gain")
                            Spacer()
                            Text(String(format: "%+.1f dB", model.transmitGainDB))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $model.transmitGainDB,
                            in: TransmitAudioGain.minDecibels...TransmitAudioGain.maxDecibels,
                            step: 0.5
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("TX Mic Level")
                            Spacer()
                            Text(model.micClipped ? "CLIP" : String(format: "%.0f%%", model.micPeakLevel * 100))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(model.micClipped ? .red : .secondary)
                        }
                        ProgressView(value: Double(min(max(model.micPeakLevel, 0), 1)))
                            .tint(model.micClipped ? .red : .accentColor)
                    }

                    Button {
                        showingRecordingDetails = true
                    } label: {
                        HStack {
                            Label("Recording & Export", systemImage: "waveform")
                            Spacer()
                            if let folder = model.recording.recordingFolderName {
                                Text(folder)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Connection & Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showingRecordingDetails) {
                RecordingDetailsView(model: model)
            }
        }
    }
}
