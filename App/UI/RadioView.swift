// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

struct RadioView: View {
    private enum DashboardTab: String, CaseIterable {
        case quickTune = "Quick Tune"
        case log = "Log"
    }

    private enum CompactSliderKind: String, CaseIterable {
        case txPower = "TX Pwr"
        case rfGain = "RF Gain"
    }

    private enum ScreenLayout: Equatable {
        /// Unfolded inner screen in landscape: two non-scrolling columns.
        case unfoldedLandscape(dualSliders: Bool)
        /// Outer screen in landscape: single scrollable column (including PTT card inside scroll).
        case outerLandscape
        /// Portrait (outer or inner): single scrollable column with PTT pinned at bottom.
        case portrait
    }

    @Bindable var model: RadioAppModel

    @State private var frequencyText: String = ""
    @FocusState private var frequencyFocused: Bool
    @State private var selectedTab: DashboardTab = .quickTune
    @State private var compactSliderKind: CompactSliderKind = .txPower
    @State private var editingQuickSet: QuickSet?
    @State private var showingSettings = false
    @State private var showingRecording = false
    @State private var showingVFOPopover = false
    @State private var showingNBLevelPopover = false
    @State private var showingNRLevelPopover = false
    @State private var confirmingStandby = false

    @State private var sliderPowerPercent: Double = 0
    @State private var isDraggingPower = false
    @State private var sliderRFGainPercent: Double = 100
    @State private var isDraggingRFGain = false
    @State private var sliderNBLevelPercent: Double = 50
    @State private var isDraggingNBLevel = false
    @State private var sliderNRLevelPercent: Double = 50
    @State private var isDraggingNRLevel = false
    @State private var isHoldingPTT = false
    @State private var viewportSize: CGSize = .zero

    private func resolveLayout(for size: CGSize) -> ScreenLayout {
        if size.width >= 600 && size.height >= 500 && size.width >= size.height {
            return .unfoldedLandscape(dualSliders: size.height >= 540)
        }
        if size.width > size.height {
            return .outerLandscape
        }
        return .portrait
    }

    var body: some View {
        let layout = resolveLayout(for: viewportSize)
        let isUnfoldedLandscape: Bool = {
            if case .unfoldedLandscape = layout { return true }
            return false
        }()

        NavigationStack {
            Group {
                switch layout {
                case .unfoldedLandscape(let dualSliders):
                    VStack(spacing: 10) {
                        wideHeaderBar

                        HStack(alignment: .top, spacing: 14) {
                            VStack(spacing: 10) {
                                frequencyAndModeCard(unfoldedLandscape: true)
                                rfPowerAndGainCard(singleRowToggle: !dualSliders)
                                transmitCard(compact: true)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                            VStack(spacing: 10) {
                                metersCard(compact: false)
                                quickTuneAndLogCard(unfoldedLandscape: true)
                                if selectedTab == .quickTune {
                                    Spacer(minLength: 0)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                case .outerLandscape, .portrait:
                    let isOuterLandscape = (layout == .outerLandscape)
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(spacing: 12) {
                                statusCard
                                frequencyAndModeCard(unfoldedLandscape: false)
                                metersCard(compact: isOuterLandscape)
                                rfPowerAndGainCard(singleRowToggle: false)
                                quickTuneAndLogCard(unfoldedLandscape: false)
                            }
                            .padding(12)
                        }
                        Divider()
                        if isOuterLandscape {
                            outerLandscapeTransmitBar
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.bar)
                        } else {
                            transmitCard(compact: false)
                                .padding(12)
                                .background(.bar)
                        }
                    }
                }
            }
            .navigationTitle(headerTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isUnfoldedLandscape ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    radioSwitcherMenu
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    muteToolbarButton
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
            .onChange(of: layout) { _, _ in
                model.disarmForUIInteraction(reason: "Screen layout changed")
            }
        }
        .background {
            // Measure viewport ignoring the software keyboard so opening the keypad never flips layouts.
            GeometryReader { proxy in
                Color.clear
                    .onAppear { viewportSize = proxy.size }
                    .onChange(of: proxy.size) { _, newSize in
                        viewportSize = newSize
                    }
            }
            .ignoresSafeArea(.keyboard)
        }
        .onAppear {
            sliderPowerPercent = Double(model.state.rfPowerPercent)
            sliderRFGainPercent = Double(model.state.rfGainPercent)
            sliderNBLevelPercent = Double(model.state.noiseBlankerLevelPercent)
            sliderNRLevelPercent = Double(model.state.noiseReductionLevelPercent)
        }
        .onChange(of: model.state.frequencyHz) { _, newHz in
            if !frequencyFocused && newHz > 0 {
                frequencyText = FrequencyInput.kilohertz(newHz)
            }
        }
        .onChange(of: model.state.rfPowerPercent) { _, newPct in
            if !isDraggingPower { sliderPowerPercent = Double(newPct) }
        }
        .onChange(of: model.state.rfGainPercent) { _, newPct in
            if !isDraggingRFGain { sliderRFGainPercent = Double(newPct) }
        }
        .onChange(of: model.state.noiseBlankerLevelPercent) { _, newPct in
            if !isDraggingNBLevel { sliderNBLevelPercent = Double(newPct) }
        }
        .onChange(of: model.state.noiseReductionLevelPercent) { _, newPct in
            if !isDraggingNRLevel { sliderNRLevelPercent = Double(newPct) }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .log { model.markLogRead() }
        }
        .confirmationDialog(
            "Place Radio in Standby?",
            isPresented: $confirmingStandby,
            titleVisibility: .visible
        ) {
            Button("Power Off (Standby)", role: .destructive) {
                Task { await model.powerOffRadio() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sends CI-V power-off (18 00) and disconnects this session.")
        }
        .sheet(isPresented: $showingSettings) {
            ConnectionSettingsView(model: model)
        }
        .sheet(isPresented: $showingRecording) {
            RecordingDetailsView(model: model)
        }
        .sheet(isPresented: $showingVFOPopover) {
            VFOSplitToneSheet(model: model)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $editingQuickSet) { item in
            QuickSetEditorSheet(item: item) { updated in
                model.updateQuickSet(updated)
            }
        }
    }

    private var headerTitle: String {
        let name = model.state.connectedRadioName
        return name.isEmpty ? model.savedConnection.displayTitle : name
    }

    private var radioSwitcherMenu: some View {
        Menu {
            if model.savedProfiles.isEmpty {
                Button("Add Radio in Settings…") {
                    model.disarmForUIInteraction(reason: "Settings opened")
                    showingSettings = true
                }
            } else {
                Section("Saved Radios") {
                    ForEach(model.savedProfiles) { profile in
                        Button {
                            model.disarmForUIInteraction(reason: "Radio switched")
                            Task {
                                await model.selectSavedProfile(profile, connectImmediately: true)
                            }
                        } label: {
                            HStack {
                                Text(profile.displayTitle)
                                if profile.id == model.activeProfileID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Button {
                    model.disarmForUIInteraction(reason: "Settings opened")
                    showingSettings = true
                } label: {
                    Label("Manage Radios…", systemImage: "gearshape")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(headerTitle)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel("Select Saved Radio")
    }

    private var muteToolbarButton: some View {
        Button {
            model.toggleReceiveMute()
        } label: {
            Image(systemName: model.isReceiveMuted ? "speaker.slash.fill" : "speaker.wave.2")
                .foregroundStyle(model.isReceiveMuted ? .orange : .primary)
        }
        .accessibilityLabel(model.isReceiveMuted ? "Unmute Receive Audio" : "Mute Receive Audio")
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

    private var remotePowerButton: some View {
        Group {
            if model.state.phase.hasOpenSession {
                Button {
                    model.disarmForUIInteraction(reason: "Standby requested")
                    confirmingStandby = true
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.orange)
                .accessibilityLabel("Radio Standby Power Off")
            } else if !model.savedConnection.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    Task { await model.wakeAndConnect() }
                } label: {
                    Label("Wake", systemImage: "power")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.green)
                .disabled(model.state.phase == .connecting)
                .accessibilityLabel("Wake Radio and Connect")
            }
        }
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
            radioSwitcherMenu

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

            remotePowerButton
            connectToggleButton

            muteToolbarButton
                .buttonStyle(.borderless)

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
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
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
                remotePowerButton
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

    private func frequencyAndModeCard(unfoldedLandscape: Bool) -> some View {
        let enabled = model.state.phase.hasOpenSession
        let profile = model.savedConnection.profile
        let supportsP2 = profile.supportsPreamp2(atFrequencyHz: model.state.frequencyHz)
        let preampActive = model.state.preamp != .off

        return VStack(alignment: .leading, spacing: unfoldedLandscape ? 9 : 11) {
            // Row 1: VFO Frequency Readout + Direct kHz Entry
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.state.frequencyHz > 0 ? FrequencyInput.kilohertz(model.state.frequencyHz) : "—")
                    .font(.system(size: unfoldedLandscape ? 28 : 30, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                Text("kHz")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                if let unsupported = model.state.unsupportedModeCode {
                    Text(RadioMode.displayName(forCIVCode: unsupported))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    TextField("Set kHz", text: $frequencyText)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: frequencyFocused ? 86 : 108)
                        .focused($frequencyFocused)
                        .disabled(!enabled)
                        .onSubmit { applyFrequencyInput() }

                    if frequencyFocused {
                        Button("Set") {
                            applyFrequencyInput()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(FrequencyInput.hertz(fromKHz: frequencyText) == nil)
                    }
                }
            }

            // Row 2: Tactile Step Tuning (-  [ 1 kHz ]  +) + VFO / Split / Repeater Button
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Button {
                        Task { await model.stepFrequency(direction: -1) }
                    } label: {
                        Image(systemName: "minus")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!enabled)
                    .accessibilityLabel("Step Frequency Down")

                    Button {
                        model.cycleTuningStep()
                    } label: {
                        Text(model.tuningStep.label)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .lineLimit(1)
                            .frame(minWidth: 66)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .contextMenu {
                        ForEach(TuningStep.allCases, id: \.self) { step in
                            Button {
                                model.tuningStep = step
                            } label: {
                                HStack {
                                    Text(step.label)
                                    if model.tuningStep == step {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    .accessibilityLabel("Tuning Step")
                    .accessibilityValue(model.tuningStep.label)

                    Button {
                        Task { await model.stepFrequency(direction: 1) }
                    } label: {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!enabled)
                    .accessibilityLabel("Step Frequency Up")
                }

                Spacer(minLength: 8)

                Button {
                    model.disarmForUIInteraction(reason: "VFO & Split popover opened")
                    showingVFOPopover = true
                } label: {
                    HStack(spacing: 4) {
                        Text(model.state.vfoSummaryBadge)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .tint(model.state.hasNonDefaultVFOSplitOrTone ? .orange : .secondary.opacity(0.25))
                .foregroundStyle(model.state.hasNonDefaultVFOSplitOrTone ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("VFO, Split, and Repeater")
            }

            // Row 3: Operating Modes (LSB / USB / AM / FM) + DATA
            HStack(spacing: 8) {
                ForEach(RadioMode.allCases, id: \.self) { mode in
                    let selected = model.state.unsupportedModeCode == nil && model.state.mode == mode
                    Button(mode.rawValue.uppercased()) {
                        Task { await model.setOperatingMode(mode, dataMode: model.state.dataMode, filter: model.state.filter) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(selected ? .accentColor : .secondary.opacity(0.25))
                    .foregroundStyle(selected ? .white : .primary)
                    .disabled(!enabled)
                }

                Spacer(minLength: 6)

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
                .controlSize(.small)
                .tint(model.state.dataMode ? .orange : .secondary.opacity(0.25))
                .foregroundStyle(model.state.dataMode ? .white : .primary)
                .disabled(!enabled)
            }

            // Row 4: IF Filters (FIL1 / FIL2 / FIL3) + Speech Compressor (COMP)
            HStack(spacing: 8) {
                Text("Filter")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                ForEach(1...3, id: \.self) { filter in
                    filterButton(filter)
                }

                Spacer(minLength: 8)

                Button("COMP") {
                    Task { await model.toggleCompressor() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(model.state.compressorEnabled ? .purple : .secondary.opacity(0.25))
                .foregroundStyle(model.state.compressorEnabled ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("Speech Compressor")
                .accessibilityValue(model.state.compressorEnabled ? "On" : "Off")
            }

            Divider()

            // Row 5: Dedicated Front-End / Receiver DSP Row (ATT · P.AMP · NB · NR · ANF)
            HStack(spacing: 8) {
                if profile.supportsAttenuator {
                    Button("ATT") {
                        Task { await model.toggleAttenuator() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(model.state.attenuatorEnabled ? .brown : .secondary.opacity(0.25))
                    .foregroundStyle(model.state.attenuatorEnabled ? .white : .primary)
                    .disabled(!enabled)
                    .accessibilityLabel("20 dB Attenuator")
                    .accessibilityValue(model.state.attenuatorEnabled ? "20 dB" : "Off")
                }

                Button(model.state.preamp.shortLabel) {
                    Task { await model.cyclePreamp() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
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

                DSPLevelChip(
                    title: "NB",
                    accessibilityTitle: "Noise Blanker",
                    isOn: model.state.noiseBlankerEnabled,
                    levelPercent: Int(sliderNBLevelPercent.rounded()),
                    activeTint: .teal,
                    enabled: enabled,
                    showPopover: $showingNBLevelPopover,
                    onToggle: { Task { await model.toggleNoiseBlanker() } }
                ) {
                    LevelSliderPopover(
                        title: "Noise Blanker Level",
                        percent: $sliderNBLevelPercent,
                        isDragging: $isDraggingNBLevel
                    ) { pct in
                        Task { await model.setNoiseBlankerLevelPercent(pct) }
                    }
                }

                DSPLevelChip(
                    title: "NR",
                    accessibilityTitle: "Noise Reduction",
                    isOn: model.state.noiseReductionEnabled,
                    levelPercent: Int(sliderNRLevelPercent.rounded()),
                    activeTint: .cyan,
                    enabled: enabled,
                    showPopover: $showingNRLevelPopover,
                    onToggle: { Task { await model.toggleNoiseReduction() } }
                ) {
                    LevelSliderPopover(
                        title: "Noise Reduction Level",
                        percent: $sliderNRLevelPercent,
                        isDragging: $isDraggingNRLevel
                    ) { pct in
                        Task { await model.setNoiseReductionLevelPercent(pct) }
                    }
                }

                Button("ANF") {
                    Task { await model.toggleAutoNotch() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(model.state.autoNotchEnabled ? .mint : .secondary.opacity(0.25))
                .foregroundStyle(model.state.autoNotchEnabled ? .white : .primary)
                .disabled(!enabled)
                .accessibilityLabel("Auto Notch Filter")
                .accessibilityValue(model.state.autoNotchEnabled ? "On" : "Off")

                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func filterButton(_ filter: Int) -> some View {
        let selected = model.state.filter == filter
        return Button("FIL\(filter)") {
            Task {
                await model.setOperatingMode(model.state.mode, dataMode: model.state.dataMode, filter: filter)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(selected ? .accentColor : .secondary.opacity(0.2))
        .foregroundStyle(selected ? .white : .primary)
        .disabled(!model.state.phase.hasOpenSession)
    }

    private func rfPowerAndGainCard(singleRowToggle: Bool) -> some View {
        let enabled = model.state.phase.hasOpenSession
        let profile = model.savedConnection.profile
        let maxW = PowerReadout.maximumWatts(
            profile: profile,
            mode: model.state.mode,
            source: model.ic705PowerSource
        )
        let watts = PowerReadout.watts(percent: sliderPowerPercent, maximum: maxW)
        let powerSummary = "\(Int(sliderPowerPercent.rounded()))% · \(PowerReadout.text(watts))"
        let rfGainSummary = "\(Int(sliderRFGainPercent.rounded()))%"

        return Group {
            if singleRowToggle {
                HStack(spacing: 8) {
                    Picker("Level", selection: $compactSliderKind) {
                        Text("TX").tag(CompactSliderKind.txPower)
                        Text("RFG").tag(CompactSliderKind.rfGain)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 96)

                    if compactSliderKind == .txPower {
                        Slider(value: $sliderPowerPercent, in: 0...100, step: 1) { editing in
                            isDraggingPower = editing
                            if !editing {
                                Task { await model.setRFPowerPercent(Int(sliderPowerPercent.rounded())) }
                            }
                        }
                        .disabled(!enabled)

                        Text(powerSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 78, alignment: .trailing)
                    } else {
                        Slider(value: $sliderRFGainPercent, in: 0...100, step: 1) { editing in
                            isDraggingRFGain = editing
                            if !editing {
                                Task { await model.setRFGainPercent(Int(sliderRFGainPercent.rounded())) }
                            }
                        }
                        .disabled(!enabled)

                        Text("RFG \(rfGainSummary)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 78, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("TX Power")
                            .font(.caption.weight(.semibold))
                            .frame(width: 62, alignment: .leading)
                        Slider(value: $sliderPowerPercent, in: 0...100, step: 1) { editing in
                            isDraggingPower = editing
                            if !editing {
                                Task { await model.setRFPowerPercent(Int(sliderPowerPercent.rounded())) }
                            }
                        }
                        .disabled(!enabled)
                        Text(powerSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 82, alignment: .trailing)
                    }

                    HStack(spacing: 10) {
                        Text("RF Gain")
                            .font(.caption.weight(.semibold))
                            .frame(width: 62, alignment: .leading)
                        Slider(value: $sliderRFGainPercent, in: 0...100, step: 1) { editing in
                            isDraggingRFGain = editing
                            if !editing {
                                Task { await model.setRFGainPercent(Int(sliderRFGainPercent.rounded())) }
                            }
                        }
                        .disabled(!enabled)
                        Text(rfGainSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 82, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func metersCard(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 8) {
            MeterBarRow(
                title: "Signal",
                badgeText: model.state.ovfDetected ? "OVF" : nil,
                valueText: MeterReadout.signal(model.state.sMeterRaw),
                fraction: min(max(Double(model.state.sMeterRaw) / 241.0, 0), 1),
                tint: model.state.ovfDetected ? .red : .green
            )
            let poPct = model.state.hasTxMeters ? MeterReadout.outputPercent(model.state.outputPowerRaw) : 0
            MeterBarRow(
                title: "Output",
                badgeText: nil,
                valueText: model.state.hasTxMeters ? "\(Int(poPct.rounded()))%" : "—",
                fraction: min(max(poPct / 100.0, 0), 1),
                tint: .blue
            )
            let swrFrac = model.state.hasTxMeters
                ? min(max((MeterReadout.swr(model.state.swrRaw) - 1.0) / 2.0, 0), 1)
                : 0
            MeterBarRow(
                title: "SWR",
                badgeText: nil,
                valueText: model.state.hasTxMeters ? MeterReadout.swrText(model.state.swrRaw) : "—",
                fraction: swrFrac,
                tint: swrFrac > 0.5 ? .red : .orange
            )
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func quickTuneAndLogCard(unfoldedLandscape: Bool) -> some View {
        let gridColumns = unfoldedLandscape
            ? Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
            : [GridItem(.adaptive(minimum: 94), spacing: 8)]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Panel", selection: $selectedTab) {
                    Text("Quick Tune").tag(DashboardTab.quickTune)
                    Text(model.unreadErrorCount > 0 ? "Log (\(model.unreadErrorCount))" : "Log")
                        .tag(DashboardTab.log)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                if selectedTab == .log && !model.logExportText.isEmpty {
                    ShareLink(item: model.logExportText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Export Session Log")
                }
            }

            if selectedTab == .quickTune {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(model.quickSets) { item in
                        let isActive = model.isQuickSetActive(item)
                        Button {
                            Task { await model.applyQuickSet(item) }
                        } label: {
                            VStack(spacing: 2) {
                                Text(item.label)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                Text(item.subtitleText)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isActive ? .white.opacity(0.9) : .secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, unfoldedLandscape ? 5 : 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isActive ? .accentColor : .secondary.opacity(0.18))
                        .foregroundStyle(isActive ? .white : .primary)
                        .controlSize(.small)
                        .disabled(!model.state.phase.hasOpenSession)
                        .contextMenu {
                            Button("Edit Preset…") { editingQuickSet = item }
                            if model.state.frequencyHz > 0 {
                                Button("Save Current VFO & Mode") {
                                    var updated = item
                                    updated.frequencyKHz = FrequencyInput.kilohertz(model.state.frequencyHz)
                                    updated.mode = model.state.mode
                                    updated.dataMode = model.state.dataMode
                                    updated.filter = model.state.filter
                                    model.updateQuickSet(updated)
                                }
                                Button("Save Frequency Only") {
                                    var updated = item
                                    updated.frequencyKHz = FrequencyInput.kilohertz(model.state.frequencyHz)
                                    updated.mode = nil
                                    model.updateQuickSet(updated)
                                }
                            }
                        }
                    }
                }
            } else if unfoldedLandscape {
                ScrollView {
                    logEntriesContent
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                logEntriesContent
            }
        }
        .padding(12)
        .frame(maxHeight: unfoldedLandscape && selectedTab == .log ? .infinity : nil, alignment: .top)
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

    private var outerLandscapeTransmitBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Toggle("Arm voice", isOn: Binding(
                    get: { model.isArmed },
                    set: { armed in
                        Task { await model.setArmed(armed) }
                    }
                ))
                .font(.caption.weight(.semibold))
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(!model.canArmVoice && !model.isArmed)

                if model.state.isTransmitting {
                    Text("\(model.txRemainingSeconds)s")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(.red)
                } else if let hint = model.pttAvailabilityHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    tuneButton(title: "Low Power", kind: .lowPower)
                        .fixedSize(horizontal: true, vertical: false)
                    if model.savedConnection.profile.supportsToneTuning {
                        tuneButton(title: "Powered", kind: .powered)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    tuneButton(title: "Auto Tune", kind: .auto)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            HStack(spacing: 10) {
                HoldPTTButton(
                    isTransmitting: model.state.isTransmitting,
                    isArmed: model.isArmed,
                    enabled: model.isArmed && model.canArmVoice,
                    minHeight: 42,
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
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.octagon.fill")
                        Text("STOP")
                            .font(.caption.weight(.bold))
                    }
                    .frame(height: 42)
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityLabel("Emergency Stop")
            }
        }
    }

    private func transmitCard(compact: Bool) -> some View {
        let buttonHeight: CGFloat = compact ? 48 : 52

        return VStack(spacing: compact ? 8 : 10) {
            HStack(spacing: 8) {
                Toggle("Arm voice", isOn: Binding(
                    get: { model.isArmed },
                    set: { armed in
                        Task { await model.setArmed(armed) }
                    }
                ))
                .font(.subheadline.weight(.semibold))
                .controlSize(compact ? .small : .regular)
                .disabled(!model.canArmVoice && !model.isArmed)

                if model.state.isTransmitting {
                    Text("\(model.txRemainingSeconds)s")
                        .font(.subheadline.monospacedDigit().weight(.bold))
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 10) {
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
                            .font(.title3)
                        Text("STOP")
                            .font(.caption2.weight(.bold))
                    }
                    .frame(width: 62, height: buttonHeight)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityLabel("Emergency Stop")
            }

            HStack(spacing: 8) {
                tuneButton(title: "Low Power", kind: .lowPower)
                if model.savedConnection.profile.supportsToneTuning {
                    tuneButton(title: "Powered", kind: .powered)
                }
                tuneButton(title: "Auto Tune", kind: .auto)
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
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func tuneButton(title: String, kind: TuneKind) -> some View {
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
        .controlSize(.small)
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

// MARK: - Subviews & Popovers

private struct DSPLevelChip<PopoverContent: View>: View {
    let title: String
    let accessibilityTitle: String
    let isOn: Bool
    let levelPercent: Int
    let activeTint: Color
    let enabled: Bool
    @Binding var showPopover: Bool
    let onToggle: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @State private var didLongPress = false

    var body: some View {
        Button {
            if didLongPress {
                didLongPress = false
                return
            }
            onToggle()
        } label: {
            Text(title)
                .frame(minWidth: 28)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(isOn ? activeTint : .secondary.opacity(0.25))
        .foregroundStyle(isOn ? .white : .primary)
        .disabled(!enabled)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.35)
                .onEnded { _ in
                    guard enabled else { return }
                    didLongPress = true
                    showPopover = true
                }
        )
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            popoverContent()
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isOn ? "On, \(levelPercent) percent" : "Off, \(levelPercent) percent")
        .accessibilityAction(named: "Adjust Level") {
            showPopover = true
        }
    }
}

private struct LevelSliderPopover: View {
    let title: String
    @Binding var percent: Double
    @Binding var isDragging: Bool
    let onCommit: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(Int(percent.rounded()))%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $percent, in: 0...100, step: 1) { editing in
                isDragging = editing
                if !editing {
                    onCommit(Int(percent.rounded()))
                }
            }
        }
        .padding(16)
        .frame(width: 250)
    }
}

private struct VFOSplitToneSheet: View {
    @Bindable var model: RadioAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("VFO") {
                    HStack(spacing: 8) {
                        ForEach(VFOSlot.allCases, id: \.self) { slot in
                            let selected = model.state.activeVFO == slot
                            Button(slot.label) {
                                Task { await model.selectVFO(slot) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(selected ? .accentColor : .secondary.opacity(0.25))
                            .foregroundStyle(selected ? .white : .primary)
                        }

                        Spacer()

                        Button("A = B") {
                            Task { await model.equalizeVFOs() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("A ↔ B") {
                            Task { await model.swapVFOs() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Section("Split / Duplex Offset") {
                    Picker("Split / Duplex", selection: Binding(
                        get: { model.state.splitDuplexMode },
                        set: { mode in
                            Task { await model.setSplitDuplex(mode) }
                        }
                    )) {
                        ForEach(SplitDuplexMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("FM Repeater CTCSS Tone") {
                    Picker("Tone Mode", selection: Binding(
                        get: { model.state.repeaterToneMode },
                        set: { toneMode in
                            Task { await model.setRepeaterToneMode(toneMode) }
                        }
                    )) {
                        ForEach(RepeaterToneMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("CTCSS Frequency", selection: Binding(
                        get: { model.state.repeaterToneTenthsHz },
                        set: { tenths in
                            Task { await model.setRepeaterToneTenthsHz(tenths) }
                        }
                    )) {
                        ForEach(CTCSSTone.standardTenthsHz, id: \.self) { tenths in
                            Text(CTCSSTone.format(tenths)).tag(tenths)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            .navigationTitle("VFO, Split & Repeater")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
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
            .sensoryFeedback(.impact(weight: .medium), trigger: isTransmitting)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Hold to Talk")
            .accessibilityValue(isTransmitting ? "Transmitting" : (isArmed ? "Armed" : "Locked"))
            .accessibilityAction {
                if isTransmitting {
                    onStop()
                } else if enabled {
                    onStart()
                }
            }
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
    let badgeText: String?
    let valueText: String
    let fraction: Double
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption.weight(.medium))
                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(.red, in: Capsule())
                }
            }
            .frame(width: 68, alignment: .leading)

            ProgressView(value: fraction)
                .tint(tint)

            Text(valueText)
                .font(.caption.monospacedDigit())
                .frame(width: 60, alignment: .trailing)
        }
    }
}

private struct QuickSetEditorSheet: View {
    @State private var label: String
    @State private var frequencyKHz: String
    @State private var recallModeEnabled: Bool
    @State private var selectedMode: RadioMode
    @State private var dataMode: Bool
    @State private var filter: Int

    private let itemID: Int
    private let onSave: (QuickSet) -> Void
    @Environment(\.dismiss) private var dismiss

    init(item: QuickSet, onSave: @escaping (QuickSet) -> Void) {
        self.itemID = item.id
        self._label = State(initialValue: item.label)
        self._frequencyKHz = State(initialValue: item.frequencyKHz)
        self._recallModeEnabled = State(initialValue: item.mode != nil)
        self._selectedMode = State(initialValue: item.mode ?? .usb)
        self._dataMode = State(initialValue: item.dataMode)
        self._filter = State(initialValue: item.filter)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Preset") {
                    TextField("Label", text: $label)
                    TextField("Frequency (kHz)", text: $frequencyKHz)
                        .keyboardType(.decimalPad)
                }

                Section("Operating Mode Recall") {
                    Toggle("Also set Mode & Filter", isOn: $recallModeEnabled)

                    if recallModeEnabled {
                        Picker("Mode", selection: $selectedMode) {
                            ForEach(RadioMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue.uppercased()).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        Toggle("DATA Mode", isOn: $dataMode)

                        Picker("IF Filter", selection: $filter) {
                            Text("FIL1").tag(1)
                            Text("FIL2").tag(2)
                            Text("FIL3").tag(3)
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .navigationTitle("Edit Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(
                            QuickSet(
                                id: itemID,
                                label: label,
                                frequencyKHz: frequencyKHz,
                                mode: recallModeEnabled ? selectedMode : nil,
                                dataMode: dataMode,
                                filter: filter
                            )
                        )
                        dismiss()
                    }
                    .disabled(FrequencyInput.hertz(fromKHz: frequencyKHz) == nil)
                }
            }
        }
    }
}
