// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

struct RadioView: View {
    private enum DashboardTab: String, CaseIterable {
        case quickTune = "Quick Tune"
        case log = "Log"
    }

    @Bindable var model: RadioAppModel

    @State private var frequencyText: String = ""
    @FocusState private var frequencyFocused: Bool
    @State private var selectedTab: DashboardTab = .quickTune
    @State private var editingQuickSet: QuickSet?
    @State private var showingSettings = false
    @State private var showingRecording = false
    @State private var sliderPowerPercent: Double = 0
    @State private var isDraggingPower = false
    @State private var isHoldingPTT = false

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 600 || geometry.size.width > geometry.size.height
            NavigationStack {
                Group {
                    if wide {
                        VStack(spacing: 8) {
                            wideHeaderBar

                            HStack(alignment: .top, spacing: 12) {
                                VStack(spacing: 8) {
                                    frequencyAndModeCard(compact: true)
                                    rfPowerCard(compact: true)
                                    transmitCard(compact: true)
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                                VStack(spacing: 8) {
                                    metersCard(compact: true)
                                    quickTuneAndLogCard(compact: true)
                                    if selectedTab == .quickTune {
                                        Spacer(minLength: 0)
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    } else {
                        VStack(spacing: 0) {
                            ScrollView {
                                VStack(spacing: 12) {
                                    statusCard
                                    frequencyAndModeCard(compact: false)
                                    metersCard(compact: false)
                                    rfPowerCard(compact: false)
                                    quickTuneAndLogCard(compact: false)
                                }
                                .padding(12)
                            }
                            Divider()
                            transmitCard(compact: false)
                                .padding(12)
                                .background(.bar)
                        }
                    }
                }
                .navigationTitle(headerTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(wide ? .hidden : .visible, for: .navigationBar)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        recordingToolbarButton
                        AudioOutputPicker {
                            model.disarmForUIInteraction(reason: "Audio route picker opened")
                        }
                        .frame(width: 28, height: 28)
                        settingsToolbarButton
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        if frequencyFocused {
                            Spacer()
                            Button("Set frequency") {
                                applyFrequencyInput()
                            }
                            .fontWeight(.semibold)
                            Button("Done") {
                                frequencyFocused = false
                            }
                        }
                    }
                }
                .onChange(of: wide) { _, _ in
                    model.disarmForUIInteraction(reason: "Layout width changed")
                }
            }
        }
        .onChange(of: model.state.frequencyHz) { _, newHz in
            if !frequencyFocused && newHz > 0 {
                frequencyText = FrequencyInput.kilohertz(newHz)
            }
        }
        .onChange(of: model.state.rfPowerPercent) { _, newPct in
            if !isDraggingPower {
                sliderPowerPercent = Double(newPct)
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .log {
                model.markLogRead()
            }
        }
        .sheet(isPresented: $showingSettings) {
            ConnectionSettingsView(model: model)
        }
        .sheet(isPresented: $showingRecording) {
            RecordingDetailsView(model: model)
        }
        .sheet(item: $editingQuickSet) { item in
            QuickSetEditorSheet(item: item) { updated in
                model.updateQuickSet(updated)
            }
        }
    }

    private var headerTitle: String {
        let name = model.state.connectedRadioName
        return name.isEmpty ? model.savedConnection.profile.name : name
    }

    private var recordingToolbarButton: some View {
        Button {
            model.disarmForUIInteraction(reason: "Recording sheet opened")
            showingRecording = true
        } label: {
            Image(systemName: model.recording.isRecording ? "record.circle.fill" : "waveform")
                .foregroundStyle(model.recording.isRecording ? .red : .primary)
        }
        .accessibilityLabel(model.recording.isRecording ? "Recording active" : "Recording")
    }

    private var settingsToolbarButton: some View {
        Button {
            model.disarmForUIInteraction(reason: "Settings opened")
            showingSettings = true
        } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("Connection Settings")
    }

    private var connectToggleButton: some View {
        Button(model.state.phase.hasOpenSession ? "Disconnect" : "Connect") {
            Task {
                if model.state.phase.hasOpenSession || model.state.phase == .connecting {
                    await model.disconnect()
                } else if model.savedConnection.host.isEmpty {
                    model.disarmForUIInteraction(reason: "Settings opened")
                    showingSettings = true
                } else {
                    await model.connect()
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(model.state.phase.hasOpenSession ? .secondary : .accentColor)
    }

    private var wideHeaderBar: some View {
        HStack(spacing: 10) {
            Text(headerTitle)
                .font(.subheadline.weight(.bold))
                .lineLimit(1)

            Divider()
                .frame(height: 16)

            Circle()
                .fill(phaseColor)
                .frame(width: 9, height: 9)

            Text(model.activeErrorBanner ?? model.state.statusMessage)
                .font(.caption.weight(.medium))
                .foregroundStyle(model.activeErrorBanner != nil ? .red : .primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if model.state.phase.hasOpenSession {
                Text("\(model.state.rttMilliseconds) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            connectToggleButton

            recordingToolbarButton
                .buttonStyle(.borderless)

            AudioOutputPicker {
                model.disarmForUIInteraction(reason: "Audio route picker opened")
            }
            .frame(width: 24, height: 24)

            settingsToolbarButton
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(phaseColor)
                        .frame(width: 10, height: 10)
                    Text(model.state.statusMessage)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer()
                if model.state.phase.hasOpenSession {
                    Text("\(model.state.rttMilliseconds) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                connectToggleButton
            }

            if let error = model.activeErrorBanner {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func frequencyAndModeCard(compact: Bool) -> some View {
        let enabled = model.state.phase.hasOpenSession
        let supportsP2 = model.savedConnection.profile.supportsPreamp2(atFrequencyHz: model.state.frequencyHz)
        let preampActive = model.state.preamp != .off

        return VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.state.frequencyHz > 0 ? FrequencyInput.kilohertz(model.state.frequencyHz) : "—")
                    .font(.system(size: compact ? 25 : 30, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("kHz")
                    .font(compact ? .subheadline : .headline)
                    .foregroundStyle(.secondary)
                if let unsupported = model.state.unsupportedModeCode {
                    Text(RadioMode.displayName(forCIVCode: unsupported))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                TextField("kHz", text: $frequencyText)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(compact ? .small : .regular)
                    .frame(width: compact ? 104 : 118)
                    .focused($frequencyFocused)
                    .disabled(!enabled)
                    .onSubmit { applyFrequencyInput() }
            }

            HStack(spacing: 6) {
                ForEach(RadioMode.allCases, id: \.self) { mode in
                    let selected = model.state.unsupportedModeCode == nil && model.state.mode == mode
                    Button(mode.rawValue.uppercased()) {
                        Task { await model.setOperatingMode(mode, dataMode: model.state.dataMode, filter: model.state.filter) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(compact ? .mini : .small)
                    .tint(selected ? .accentColor : .secondary.opacity(0.25))
                    .foregroundStyle(selected ? .white : .primary)
                    .disabled(!enabled)
                }

                Spacer(minLength: 4)

                Button("DATA") {
                    Task {
                        await model.setOperatingMode(
                            model.state.mode,
                            dataMode: !model.state.dataMode,
                            filter: model.state.filter
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .mini : .small)
                .tint(model.state.dataMode ? .orange : .secondary.opacity(0.25))
                .foregroundStyle(model.state.dataMode ? .white : .primary)
                .disabled(!enabled)
            }

            if !compact {
                HStack(spacing: 8) {
                    Text("Filter")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(1...3, id: \.self) { filter in
                        filterButton(filter)
                    }
                    Spacer()
                }
                Divider()
            }

            HStack(spacing: 6) {
                if compact {
                    ForEach(1...3, id: \.self) { filter in
                        filterButton(filter)
                    }
                    Spacer(minLength: 4)
                } else {
                    Text("Front End")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Button(model.state.preamp.shortLabel) {
                    Task { await model.cyclePreamp() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .mini : .small)
                .tint(preampActive ? .indigo : .secondary.opacity(0.25))
                .foregroundStyle(preampActive ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("Preamp")
                .accessibilityValue(model.state.preamp.label)
                .contextMenu {
                    Button("Off") { Task { await model.setPreamp(.off) } }
                    Button("Preamp 1") { Task { await model.setPreamp(.preamp1) } }
                    if supportsP2 {
                        Button("Preamp 2") { Task { await model.setPreamp(.preamp2) } }
                    }
                }

                Button("NB") {
                    Task { await model.toggleNoiseBlanker() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .mini : .small)
                .tint(model.state.noiseBlankerEnabled ? .teal : .secondary.opacity(0.25))
                .foregroundStyle(model.state.noiseBlankerEnabled ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("Noise Blanker")
                .accessibilityValue(model.state.noiseBlankerEnabled ? "On" : "Off")

                Button("NR") {
                    Task { await model.toggleNoiseReduction() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .mini : .small)
                .tint(model.state.noiseReductionEnabled ? .cyan : .secondary.opacity(0.25))
                .foregroundStyle(model.state.noiseReductionEnabled ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("Noise Reduction")
                .accessibilityValue(model.state.noiseReductionEnabled ? "On" : "Off")

                if !compact {
                    Spacer()
                }
            }
        }
        .padding(compact ? 10 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func filterButton(_ filter: Int) -> some View {
        Button("FIL\(filter)") {
            Task {
                await model.setOperatingMode(model.state.mode, dataMode: model.state.dataMode, filter: filter)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .tint(model.state.filter == filter ? .accentColor : .secondary)
        .disabled(!model.state.phase.hasOpenSession)
    }

    private func rfPowerCard(compact: Bool) -> some View {
        let profile = model.savedConnection.profile
        let maxW = PowerReadout.maximumWatts(
            profile: profile,
            mode: model.state.mode,
            source: model.ic705PowerSource
        )
        let watts = PowerReadout.watts(percent: sliderPowerPercent, maximum: maxW)
        let summary = "\(Int(sliderPowerPercent.rounded()))% · \(PowerReadout.text(watts))"

        return Group {
            if compact {
                HStack(spacing: 8) {
                    Text("Power")
                        .font(.caption.weight(.semibold))
                    Slider(value: $sliderPowerPercent, in: 0...100, step: 1) { editing in
                        isDraggingPower = editing
                        if !editing {
                            Task { await model.setRFPowerPercent(Int(sliderPowerPercent.rounded())) }
                        }
                    }
                    .disabled(!model.state.phase.hasOpenSession)
                    Text(summary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 78, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("RF Power")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(summary)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $sliderPowerPercent, in: 0...100, step: 1) { editing in
                        isDraggingPower = editing
                        if !editing {
                            Task { await model.setRFPowerPercent(Int(sliderPowerPercent.rounded())) }
                        }
                    }
                    .disabled(!model.state.phase.hasOpenSession)
                }
                .padding(12)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func metersCard(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 8) {
            MeterBarRow(
                title: "Signal",
                valueText: MeterReadout.signal(model.state.sMeterRaw),
                fraction: min(max(Double(model.state.sMeterRaw) / 241.0, 0), 1),
                tint: .green
            )
            let poPct = model.state.hasTxMeters ? MeterReadout.outputPercent(model.state.outputPowerRaw) : 0
            MeterBarRow(
                title: "Output",
                valueText: model.state.hasTxMeters ? "\(Int(poPct.rounded()))%" : "—",
                fraction: min(max(poPct / 100.0, 0), 1),
                tint: .blue
            )
            let swrFrac = model.state.hasTxMeters
                ? min(max((MeterReadout.swr(model.state.swrRaw) - 1.0) / 2.0, 0), 1)
                : 0
            MeterBarRow(
                title: "SWR",
                valueText: model.state.hasTxMeters ? MeterReadout.swrText(model.state.swrRaw) : "—",
                fraction: swrFrac,
                tint: swrFrac > 0.5 ? .red : .orange
            )
        }
        .padding(compact ? 10 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func quickTuneAndLogCard(compact: Bool) -> some View {
        let gridColumns = compact
            ? Array(repeating: GridItem(.flexible(), spacing: 6), count: 5)
            : [GridItem(.adaptive(minimum: 84), spacing: 8)]

        return VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            HStack {
                Picker("Panel", selection: $selectedTab) {
                    Text("Quick Tune").tag(DashboardTab.quickTune)
                    Text(model.unreadErrorCount > 0 ? "Log (\(model.unreadErrorCount))" : "Log")
                        .tag(DashboardTab.log)
                }
                .pickerStyle(.segmented)
                .controlSize(compact ? .small : .regular)

                if selectedTab == .log && !model.logExportText.isEmpty {
                    ShareLink(item: model.logExportText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Export Session Log")
                }
            }

            if selectedTab == .quickTune {
                LazyVGrid(columns: gridColumns, spacing: compact ? 6 : 8) {
                    ForEach(model.quickSets) { item in
                        Button {
                            if let hz = FrequencyInput.hertz(fromKHz: item.frequencyKHz) {
                                Task { await model.setFrequencyHz(hz) }
                            }
                        } label: {
                            VStack(spacing: 1) {
                                Text(item.label)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Text(item.frequencyKHz)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, compact ? 4 : 6)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(compact ? .small : .regular)
                        .disabled(!model.state.phase.hasOpenSession)
                        .contextMenu {
                            Button("Edit Preset") { editingQuickSet = item }
                            if model.state.frequencyHz > 0 {
                                Button("Save Current kHz") {
                                    var updated = item
                                    updated.frequencyKHz = FrequencyInput.kilohertz(model.state.frequencyHz)
                                    model.updateQuickSet(updated)
                                }
                            }
                        }
                    }
                }
            } else if compact {
                ScrollView {
                    logEntriesContent
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                logEntriesContent
            }
        }
        .padding(compact ? 10 : 12)
        .frame(maxHeight: compact && selectedTab == .log ? .infinity : nil, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var logEntriesContent: some View {
        if model.logEntries.isEmpty {
            Text("No session events yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(model.logEntries.reversed()) { entry in
                    HStack(alignment: .top, spacing: 6) {
                        Text(entry.timestamp, style: .time)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(entry.message)
                            .font(.caption)
                            .foregroundStyle(entry.isError ? .red : .primary)
                    }
                }
            }
        }
    }

    private func transmitCard(compact: Bool) -> some View {
        let buttonHeight: CGFloat = compact ? 44 : 52

        return VStack(spacing: compact ? 6 : 10) {
            HStack(spacing: 8) {
                Toggle("Arm voice", isOn: Binding(
                    get: { model.isArmed },
                    set: { armed in
                        Task { await model.setArmed(armed) }
                    }
                ))
                .font((compact ? Font.caption : Font.subheadline).weight(.semibold))
                .controlSize(compact ? .small : .regular)
                .disabled(!model.canArmVoice && !model.isArmed)

                if model.state.isTransmitting {
                    Text("\(model.txRemainingSeconds)s")
                        .font((compact ? Font.caption : Font.subheadline).monospacedDigit().weight(.bold))
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 8) {
                HoldPTTButton(
                    isTransmitting: model.state.isTransmitting,
                    isArmed: model.isArmed,
                    enabled: model.isArmed && model.canArmVoice,
                    minHeight: buttonHeight,
                    onStart: {
                        guard !isHoldingPTT else { return }
                        isHoldingPTT = true
                        Task { await model.startPTT() }
                    },
                    onStop: {
                        guard isHoldingPTT || model.state.isTransmitting else { return }
                        isHoldingPTT = false
                        Task { await model.stopPTT(reason: "Released") }
                    }
                )

                Button {
                    isHoldingPTT = false
                    Task { await model.emergencyStop() }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .font(compact ? .body : .title3)
                        Text("STOP")
                            .font(.caption2.weight(.bold))
                    }
                    .frame(width: compact ? 58 : 64, height: buttonHeight)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityLabel("Emergency Stop")
            }

            HStack(spacing: 6) {
                tuneButton(title: "Low Power", kind: .lowPower, compact: compact)
                if model.savedConnection.profile.supportsToneTuning {
                    tuneButton(title: "Powered", kind: .powered, compact: compact)
                }
                tuneButton(title: "Auto Tune", kind: .auto, compact: compact)
            }

            if let hint = model.pttAvailabilityHint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(compact ? 10 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func tuneButton(title: String, kind: TuneKind, compact: Bool) -> some View {
        Button(model.state.isTuning ? "Cancel" : title) {
            Task {
                if model.state.isTuning {
                    await model.cancelTune()
                } else {
                    await model.runTune(kind)
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(compact ? .mini : .small)
        .frame(maxWidth: .infinity)
        .disabled(!model.state.phase.hasOpenSession || model.state.isTransmitting)
    }

    private func applyFrequencyInput() {
        frequencyFocused = false
        guard let hz = FrequencyInput.hertz(fromKHz: frequencyText) else { return }
        Task { await model.setFrequencyHz(hz) }
    }

    private var phaseColor: Color {
        switch model.state.phase {
        case .ready: .green
        case .transmitting: .red
        case .tuning, .connecting, .disconnecting: .orange
        case .failed: .red
        case .disconnected: .secondary
        }
    }
}

private struct HoldPTTButton: View {
    let isTransmitting: Bool
    let isArmed: Bool
    let enabled: Bool
    let minHeight: CGFloat
    let onStart: () -> Void
    let onStop: () -> Void

    @State private var pressed = false

    var body: some View {
        Text(isTransmitting ? "Transmitting…" : (isArmed ? "Hold to Talk" : "PTT Locked"))
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(buttonColor, in: RoundedRectangle(cornerRadius: 12))
            .opacity(enabled || isTransmitting ? 1.0 : 0.45)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard enabled, !pressed else { return }
                        pressed = true
                        onStart()
                    }
                    .onEnded { _ in
                        guard pressed else { return }
                        pressed = false
                        onStop()
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hold to Talk")
            .accessibilityValue(isTransmitting ? "Transmitting" : (isArmed ? "Armed" : "Locked"))
            .accessibilityAction(named: "Start Transmit") {
                if enabled { onStart() }
            }
            .accessibilityAction(named: "Stop Transmit") {
                onStop()
            }
    }

    private var buttonColor: Color {
        if isTransmitting { return .red }
        if isArmed && enabled { return .accentColor }
        return .gray
    }
}

private struct MeterBarRow: View {
    let title: String
    let valueText: String
    let fraction: Double
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(width: 48, alignment: .leading)
            ProgressView(value: fraction)
                .tint(tint)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .frame(width: 62, alignment: .trailing)
        }
    }
}

private struct QuickSetEditorSheet: View {
    @State private var label: String
    @State private var frequencyKHz: String
    private let itemID: Int
    private let onSave: (QuickSet) -> Void
    @Environment(\.dismiss) private var dismiss

    init(item: QuickSet, onSave: @escaping (QuickSet) -> Void) {
        self.itemID = item.id
        self._label = State(initialValue: item.label)
        self._frequencyKHz = State(initialValue: item.frequencyKHz)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Label", text: $label)
                TextField("Frequency (kHz)", text: $frequencyKHz)
                    .keyboardType(.decimalPad)
            }
            .navigationTitle("Edit Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(QuickSet(id: itemID, label: label, frequencyKHz: frequencyKHz))
                        dismiss()
                    }
                    .disabled(FrequencyInput.hertz(fromKHz: frequencyKHz) == nil)
                }
            }
        }
    }
}
