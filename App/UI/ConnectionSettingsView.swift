// SPDX-License-Identifier: GPL-3.0-or-later
import IcomAudio
import IcomProtocol
import SwiftUI
import UniformTypeIdentifiers

struct ConnectionSettingsView: View {
    @Bindable var model: RadioAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: SavedConnection
    @State private var statusFeedback: String?
    @State private var quickTunesFeedback: String?
    @State private var quickTunesFeedbackIsError = false
    @State private var exportDocument = QuickTunesDocument(data: Data())
    @State private var showingQuickTunesExporter = false
    @State private var showingQuickTunesImporter = false
    @State private var showingRecordingDetails = false
    @State private var confirmingStandby = false
    @State private var confirmingClearAll = false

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
            ScrollViewReader { scrollProxy in
            Form {
                if !model.savedProfiles.isEmpty {
                    Section("Saved Radios") {
                        ForEach(model.savedProfiles) { profile in
                            Button {
                                Task {
                                    await model.selectSavedProfile(profile, connectImmediately: false)
                                    draft = profile.connection
                                    statusFeedback = "Loaded \(profile.displayTitle)."
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.displayTitle)
                                            .foregroundStyle(.primary)
                                            .font(.subheadline.weight(.medium))
                                        Text("\(profile.connection.profile.name) · \(profile.connection.host)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if profile.id == model.activeProfileID {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                        .onDelete { offsets in
                            var deleteError: String?
                            for index in offsets {
                                let id = model.savedProfiles[index].id
                                do {
                                    try model.deleteSavedProfile(id: id)
                                } catch {
                                    deleteError = error.localizedDescription
                                }
                            }
                            draft = model.savedConnection
                            if let deleteError {
                                statusFeedback = deleteError
                            }
                        }
                    }
                }

                Section {
                    TextField("Nickname (optional, e.g. Shack 7300)", text: $draft.name)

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

                    HStack(spacing: 10) {
                        Button("Save") {
                            do {
                                try model.saveCredentials(draft, asNewProfile: false)
                                statusFeedback = "Saved in Keychain."
                            } catch {
                                statusFeedback = error.localizedDescription
                            }
                        }
                        .disabled(!credentialsValid)

                        Button("Save as New") {
                            do {
                                try model.saveCredentials(draft, asNewProfile: true)
                                statusFeedback = "Added \(draft.displayTitle)."
                            } catch {
                                statusFeedback = error.localizedDescription
                            }
                        }
                        .disabled(!credentialsValid)

                        Spacer()

                        Button("Connect") {
                            Task { await model.connect(using: draft) }
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!credentialsValid)
                    }

                    HStack {
                        Button {
                            Task { await model.wakeAndConnect(using: draft) }
                            dismiss()
                        } label: {
                            Label("Wake & Connect (LAN)", systemImage: "power")
                        }
                        .disabled(!credentialsValid)

                        Spacer()

                        if model.state.phase.hasOpenSession {
                            Button(role: .destructive) {
                                confirmingStandby = true
                            } label: {
                                Label("Standby Off", systemImage: "moon.zzz")
                            }
                        }
                    }

                    Button("Clear All Saved Radios", role: .destructive) {
                        confirmingClearAll = true
                    }
                    .confirmationDialog(
                        "Clear all saved radios?",
                        isPresented: $confirmingClearAll,
                        titleVisibility: .visible
                    ) {
                        Button("Clear All", role: .destructive) {
                            do {
                                try model.clearSavedCredentials()
                                draft = model.savedConnection
                                statusFeedback = "Saved radios cleared."
                            } catch {
                                statusFeedback = error.localizedDescription
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Removes every saved radio and its password from this device.")
                    }

                    if let statusFeedback {
                        Text(statusFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Radio & Network")
                } footer: {
                    Text("Icom's network protocol isn't encrypted. Use it on your home network or a VPN such as Tailscale, and never forward ports 50001–50003 to the internet.")
                }

                if draft.profile == .ic705 || model.radioProfile == .ic705 {
                    Section("IC-705 Supply") {
                        Picker("Power Source", selection: $model.ic705PowerSource) {
                            ForEach(IC705PowerSource.allCases, id: \.self) { source in
                                Text(source.title).tag(source)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    Toggle("Keep Screen Awake", isOn: $model.keepScreenAwake)
                } header: {
                    Text("Display")
                } footer: {
                    Text("Prevents auto-lock while connecting or connected. Turn off to let the screen lock while listening in the background.")
                }

                Section {
                    Picker("Receive Buffer", selection: $model.receiveBuffer) {
                        ForEach(ReceiveBufferSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Receive Buffer")
                } footer: {
                    Text("Queues \(model.receiveBuffer.rawValue) ms of audio. Choose High if audio breaks up over a VPN or cellular, Low for the least delay at home.")
                }

                Section {
                    Button {
                        do {
                            let data = try model.exportQuickSetsJSON()
                            exportDocument = QuickTunesDocument(data: data)
                            showingQuickTunesExporter = true
                            quickTunesFeedback = nil
                            quickTunesFeedbackIsError = false
                        } catch {
                            quickTunesFeedback = "Export failed: \(error.localizedDescription)"
                            quickTunesFeedbackIsError = true
                        }
                    } label: {
                        Label("Export Quick Tunes…", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        showingQuickTunesImporter = true
                        quickTunesFeedback = nil
                        quickTunesFeedbackIsError = false
                    } label: {
                        Label("Import Quick Tunes…", systemImage: "square.and.arrow.down")
                    }

                    if let quickTunesFeedback {
                        Text(quickTunesFeedback)
                            .font(.caption)
                            .foregroundStyle(quickTunesFeedbackIsError ? .red : .secondary)
                    }
                } header: {
                    Text("Quick Tunes")
                } footer: {
                    Text("Export your \(model.quickSets.count) Quick Tune presets to a JSON file or import them from a file.")
                }
                .id("settingsQuickTunesSection")

                Section("Modulation Paths") {
                    let activeProfile = draft.profile
                    Toggle("Manage DATA MOD", isOn: Binding(
                        get: { model.state.managesDataMod },
                        set: { enabled in
                            Task { await model.setModulationManagement(.data, enabled: enabled) }
                        }
                    ))
                    HStack {
                        Text("DATA MOD Source")
                        Spacer()
                        Text(model.radioProfile.sourceName(for: model.state.dataModSource))
                            .foregroundStyle(.secondary)
                    }
                    Picker("DATA MOD Restore", selection: Binding(
                        get: { model.modulationRestoreTarget(for: .data, profile: activeProfile) },
                        set: { value in
                            Task { await model.setModulationRestoreTarget(.data, source: value, profile: activeProfile) }
                        }
                    )) {
                        ForEach(activeProfile.selectableRestoreModValues, id: \.self) { value in
                            Text(activeProfile.sourceName(for: value)).tag(value)
                        }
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
                        Text(model.radioProfile.sourceName(for: model.state.voiceModSource))
                            .foregroundStyle(.secondary)
                    }
                    Picker("DATA OFF MOD Restore", selection: Binding(
                        get: { model.modulationRestoreTarget(for: .voice, profile: activeProfile) },
                        set: { value in
                            Task { await model.setModulationRestoreTarget(.voice, source: value, profile: activeProfile) }
                        }
                    )) {
                        ForEach(activeProfile.selectableRestoreModValues, id: \.self) { value in
                            Text(activeProfile.sourceName(for: value)).tag(value)
                        }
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

                Section("About") {
                    NavigationLink("Licenses") { LicensesView() }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileExporter(
                isPresented: $showingQuickTunesExporter,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "IcomRemote-QuickTunes"
            ) { result in
                switch result {
                case .success(let url):
                    quickTunesFeedback = "Exported \(model.quickSets.count) Quick Tunes to \(url.lastPathComponent)."
                    quickTunesFeedbackIsError = false
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        quickTunesFeedback = "Export failed: \(error.localizedDescription)"
                        quickTunesFeedbackIsError = true
                    }
                }
            }
            .fileImporter(
                isPresented: $showingQuickTunesImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        let summary = try model.importQuickSetsJSON(data)
                        quickTunesFeedback = summary
                        quickTunesFeedbackIsError = false
                    } catch {
                        quickTunesFeedback = "Import failed: \(error.localizedDescription)"
                        quickTunesFeedbackIsError = true
                    }
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        quickTunesFeedback = "Import failed: \(error.localizedDescription)"
                        quickTunesFeedbackIsError = true
                    }
                }
            }
            .confirmationDialog(
                "Place Radio in Standby?",
                isPresented: $confirmingStandby,
                titleVisibility: .visible
            ) {
                Button("Power Off (Standby)", role: .destructive) {
                    Task {
                        await model.powerOffRadio()
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Sends CI-V power-off (18 00) and disconnects this session.")
            }
            .sheet(isPresented: $showingRecordingDetails) {
                RecordingDetailsView(model: model)
            }
            #if DEBUG
            .onAppear {
                if ProcessInfo.processInfo.arguments.contains("-screenshotSettingsBottom") {
                    Task {
                        try? await Task.sleep(for: .milliseconds(350))
                        scrollProxy.scrollTo("settingsQuickTunesSection", anchor: .top)
                    }
                }
            }
            #endif
            }
        }
    }
}

private struct QuickTunesDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
