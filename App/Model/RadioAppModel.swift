// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomAudio
import IcomProtocol
import Observation
import SwiftUI
import UIKit

struct QuickSet: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var label: String
    var frequencyKHz: String
    var mode: RadioMode?
    var dataMode: Bool
    var filter: Int

    init(
        id: Int,
        label: String,
        frequencyKHz: String,
        mode: RadioMode? = nil,
        dataMode: Bool = false,
        filter: Int = 1
    ) {
        self.id = id
        self.label = label
        self.frequencyKHz = frequencyKHz
        self.mode = mode
        self.dataMode = dataMode
        self.filter = filter
    }

    var subtitleText: String {
        guard let mode else { return frequencyKHz }
        let suffix = dataMode ? "\(mode.rawValue.uppercased())-D" : mode.rawValue.uppercased()
        return "\(frequencyKHz) · \(suffix)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, frequencyKHz, mode, dataMode, filter
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(Int.self, forKey: .id)
        self.label = try container.decode(String.self, forKey: .label)
        self.frequencyKHz = try container.decode(String.self, forKey: .frequencyKHz)
        self.mode = try container.decodeIfPresent(RadioMode.self, forKey: .mode)
        self.dataMode = try container.decodeIfPresent(Bool.self, forKey: .dataMode) ?? false
        self.filter = try container.decodeIfPresent(Int.self, forKey: .filter) ?? 1
    }

    static let defaults: [QuickSet] = [
        QuickSet(id: 0, label: "80m", frequencyKHz: "3900", mode: .lsb),
        QuickSet(id: 1, label: "60m", frequencyKHz: "5357", mode: .usb),
        QuickSet(id: 2, label: "40m FT8", frequencyKHz: "7074", mode: .usb, dataMode: true),
        QuickSet(id: 3, label: "40m SSB", frequencyKHz: "7200", mode: .lsb),
        QuickSet(id: 4, label: "30m", frequencyKHz: "10136", mode: .usb, dataMode: true),
        QuickSet(id: 5, label: "20m FT8", frequencyKHz: "14074", mode: .usb, dataMode: true),
        QuickSet(id: 6, label: "20m SSB", frequencyKHz: "14200", mode: .usb),
        QuickSet(id: 7, label: "17m", frequencyKHz: "18130", mode: .usb),
        QuickSet(id: 8, label: "15m", frequencyKHz: "21300", mode: .usb),
        QuickSet(id: 9, label: "12m", frequencyKHz: "24940", mode: .usb),
        QuickSet(id: 10, label: "10m FT8", frequencyKHz: "28074", mode: .usb, dataMode: true),
        QuickSet(id: 11, label: "10m SSB", frequencyKHz: "28400", mode: .usb),
        QuickSet(id: 12, label: "6m", frequencyKHz: "50125", mode: .usb),
        QuickSet(id: 13, label: "2m", frequencyKHz: "144200", mode: .usb),
        QuickSet(id: 14, label: "70cm", frequencyKHz: "432100", mode: .usb)
    ]
}

struct RadioLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let isError: Bool
    let message: String
}

/// Top-level `@Observable` application state coordinating the protocol client, audio session, recording, and Live Activity.
@Observable
@MainActor
final class RadioAppModel {
    static let shared = RadioAppModel()

    private static let quickSetsKey = "icom.quickSets.v1"
    private static let powerSourceKey = "icom.ic705.powerSource"
    private static let txGainKey = "icom.audio.transmitGainDB"
    private static let tuningStepKey = "icom.vfo.tuningStepHz"
    private static let keepScreenAwakeKey = "icom.display.keepScreenAwake"
    private static let manageDataModKey = "icom.mod.manageData"
    private static let manageVoiceModKey = "icom.mod.manageVoice"
    private static let restoreDataModKeyPrefix = "icom.mod.restoreData."
    private static let restoreVoiceModKeyPrefix = "icom.mod.restoreVoice."
    private static let clientNameKey = "icom.client.installName"
    private static let maxLogEntries = 500
    private static let maxConsecutiveTxAudioFailures = 5

    private let client: any RadioClientProtocol
    private let defaults: UserDefaults
    private let installClientName: String
    private var maxTxSeconds: Int {
        max(1, Int(client.maxTransmitDuration.components.seconds))
    }
    let audio = AudioSessionController()
    let recording = RecordingCoordinator()
    let liveActivity = RadioActivityController()
    let connectionStore = ConnectionStore()

    private(set) var state = RadioState()
    var savedConnection: SavedConnection
    private(set) var savedProfiles: [SavedRadioProfile]
    private(set) var activeProfileID: UUID?

    var ic705PowerSource: IC705PowerSource {
        didSet { defaults.set(ic705PowerSource.rawValue, forKey: Self.powerSourceKey) }
    }
    var tuningStep: TuningStep {
        didSet { defaults.set(tuningStep.rawValue, forKey: Self.tuningStepKey) }
    }
    var keepScreenAwake: Bool {
        didSet {
            defaults.set(keepScreenAwake, forKey: Self.keepScreenAwakeKey)
            syncIdleTimer()
        }
    }
    var transmitGainDB: Double {
        didSet {
            let clamped = min(max(transmitGainDB, TransmitAudioGain.minDecibels), TransmitAudioGain.maxDecibels)
            if clamped != transmitGainDB { transmitGainDB = clamped; return }
            audio.transmitGainDB = clamped
            defaults.set(clamped, forKey: Self.txGainKey)
        }
    }
    var quickSets: [QuickSet] {
        didSet {
            if let data = try? JSONEncoder().encode(quickSets) {
                defaults.set(data, forKey: Self.quickSetsKey)
            }
        }
    }

    private(set) var sceneActive: Bool = true
    private(set) var currentScenePhase: ScenePhase = .active
    private(set) var activeSessionID = UUID()
    private(set) var txRemainingSeconds: Int
    private(set) var micPeakLevel: Float = 0
    private(set) var micClipped: Bool = false
    private(set) var logEntries: [RadioLogEntry] = []
    private(set) var unreadErrorCount: Int = 0
    private(set) var logExportText: String = ""
    private(set) var activeErrorBanner: String?
    private(set) var pendingFrequencyHz: UInt64?

    @ObservationIgnored private var frequencyFlushTask: Task<Void, Never>?
    @ObservationIgnored private var activeCaptureGeneration: UUID?
    @ObservationIgnored private var consecutiveTxAudioSendFailures = 0
    @ObservationIgnored private var txCountdownTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
    @ObservationIgnored private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var isArmed: Bool { state.isPTTArmed }
    var isReceiveMuted: Bool { audio.isReceiveMuted }
    var displayedFrequencyHz: UInt64 { pendingFrequencyHz ?? state.frequencyHz }

    var canArmVoice: Bool {
        state.phase.hasOpenSession
            && sceneActive
            && audio.isRunning
            && audio.microphoneAvailable
            && !audio.isAirPlayOutput
            && state.unsupportedModeCode == nil
            && state.mode.supportsVoicePTT
            && !state.isTuning
            && !state.transmitUncertain
    }

    var pttAvailabilityHint: String? {
        if !state.phase.hasOpenSession { return "Connect to a radio to transmit." }
        if !sceneActive { return "Return app to foreground to transmit." }
        if audio.isAirPlayOutput { return "AirPlay output is receive-only. Switch route to transmit." }
        if !audio.isRunning { return "Audio engine inactive." }
        if !audio.microphoneAvailable { return "Microphone unavailable on current audio route." }
        if state.unsupportedModeCode != nil || !state.mode.supportsVoicePTT {
            return "Voice PTT unavailable in \(state.operatingModeDisplay) mode."
        }
        if state.isTuning { return "Tuning in progress." }
        if state.transmitUncertain { return "TX state uncertain — tap Emergency STOP." }
        if !isArmed { return "Enable Arm voice to unlock PTT." }
        return nil
    }

    init(client: any RadioClientProtocol = RSBA1ClientActor(), defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
        self.txRemainingSeconds = max(1, Int(client.maxTransmitDuration.components.seconds))

        if let existingClientName = defaults.string(forKey: Self.clientNameKey),
           !existingClientName.isEmpty {
            self.installClientName = existingClientName
        } else {
            let suffix = String(UUID().uuidString.prefix(4)).uppercased()
            let generated = "icom-ios-\(suffix)"
            defaults.set(generated, forKey: Self.clientNameKey)
            self.installClientName = generated
        }

        let catalog = connectionStore.loadCatalog()
        self.savedConnection = catalog.activeConnection
        self.savedProfiles = catalog.profiles
        self.activeProfileID = catalog.activeProfileID

        if let rawSource = defaults.string(forKey: Self.powerSourceKey),
           let source = IC705PowerSource(rawValue: rawSource) {
            self.ic705PowerSource = source
        } else {
            self.ic705PowerSource = .external
        }

        let storedStep = defaults.integer(forKey: Self.tuningStepKey)
        self.tuningStep = TuningStep(rawValue: storedStep) ?? .khz1
        self.keepScreenAwake = defaults.object(forKey: Self.keepScreenAwakeKey) as? Bool ?? true

        let storedGain = defaults.object(forKey: Self.txGainKey) as? Double ?? 0.0
        let clampedGain = min(max(storedGain, TransmitAudioGain.minDecibels), TransmitAudioGain.maxDecibels)
        self.transmitGainDB = clampedGain
        self.audio.transmitGainDB = clampedGain

        if let data = defaults.data(forKey: Self.quickSetsKey),
           let decoded = try? JSONDecoder().decode([QuickSet].self, from: data),
           decoded.count == 15 {
            self.quickSets = decoded
        } else {
            self.quickSets = QuickSet.defaults
        }

        let initialManageData = defaults.object(forKey: Self.manageDataModKey) as? Bool ?? true
        let initialManageVoice = defaults.object(forKey: Self.manageVoiceModKey) as? Bool ?? true
        self.state.managesDataMod = initialManageData
        self.state.managesVoiceMod = initialManageVoice

        startEventLoops()
        let initialDataRestore = modulationRestoreTarget(for: .data, profile: catalog.activeConnection.profile)
        let initialVoiceRestore = modulationRestoreTarget(for: .voice, profile: catalog.activeConnection.profile)
        Task { [client] in
            await client.setModulationRestoreTarget(.data, source: initialDataRestore)
            await client.setModulationRestoreTarget(.voice, source: initialVoiceRestore)
            try? await client.setModulationManagement(.data, enabled: initialManageData)
            try? await client.setModulationManagement(.voice, enabled: initialManageVoice)
        }
    }

    // MARK: - Connection, Saved Radios & Remote Power

    func connect(using connection: SavedConnection? = nil) async {
        await performConnect(using: connection, wakeRadio: false)
    }

    func wakeAndConnect(using connection: SavedConnection? = nil) async {
        await performConnect(using: connection, wakeRadio: true)
    }

    private func performConnect(using connection: SavedConnection?, wakeRadio: Bool) async {
        let target = connection ?? savedConnection
        var credentialSaveWarning: String?
        if let connection {
            do {
                try saveCredentials(connection, asNewProfile: false)
            } catch {
                let message = "Could not save credentials to Keychain: \(error.localizedDescription)"
                credentialSaveWarning = message
                appendLog(message, isError: true)
            }
        }
        activeErrorBanner = credentialSaveWarning
        activeSessionID = UUID()

        let config = RadioConnectionConfig(
            host: target.host.trimmingCharacters(in: .whitespacesAndNewlines),
            profile: target.profile,
            username: target.username,
            password: target.password,
            clientName: installClientName
        )
        await client.setModulationRestoreTarget(
            .data,
            source: modulationRestoreTarget(for: .data, profile: target.profile)
        )
        await client.setModulationRestoreTarget(
            .voice,
            source: modulationRestoreTarget(for: .voice, profile: target.profile)
        )
        await audio.start(playbackOnly: true)
        do {
            if wakeRadio {
                try await client.wakeAndConnect(config: config)
            } else {
                try await client.connect(config: config)
            }
        } catch {
            appendLog(error.localizedDescription, isError: true)
            activeErrorBanner = error.localizedDescription
        }
    }

    func disconnect() async {
        await disarmAndStopTx(reason: "Disconnected")
        if recording.isRecording { await recording.stop() }
        await client.disconnect()
        await audio.stop()
        liveActivity.end()
        endBackgroundTask()
        syncIdleTimer()
    }

    func powerOffRadio() async {
        await disarmAndStopTx(reason: "Radio standby")
        if recording.isRecording { await recording.stop() }
        do {
            try await client.powerOffAndDisconnect()
            appendLog("Radio placed in standby.", isError: false)
        } catch {
            reportActionError(error)
            await client.disconnect()
        }
        await audio.stop()
        liveActivity.end()
        endBackgroundTask()
        syncIdleTimer()
    }

    func saveCredentials(_ connection: SavedConnection, asNewProfile: Bool = false) throws {
        var normalized = connection
        let trimmedHost = connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.host = trimmedHost
        savedConnection = normalized

        if !trimmedHost.isEmpty {
            if asNewProfile {
                if let dupIdx = savedProfiles.firstIndex(where: {
                    $0.connection.profile == normalized.profile
                        && $0.connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
                            .caseInsensitiveCompare(trimmedHost) == .orderedSame
                        && $0.connection.username == normalized.username
                }) {
                    savedProfiles[dupIdx].connection = normalized
                    activeProfileID = savedProfiles[dupIdx].id
                } else {
                    let entry = SavedRadioProfile(connection: normalized)
                    savedProfiles.append(entry)
                    activeProfileID = entry.id
                }
            } else if let activeID = activeProfileID,
                      let idx = savedProfiles.firstIndex(where: { $0.id == activeID }) {
                savedProfiles[idx].connection = normalized
            } else if let matchIdx = savedProfiles.firstIndex(where: {
                $0.connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmedHost) == .orderedSame
                    && $0.connection.profile == normalized.profile
            }) {
                savedProfiles[matchIdx].connection = normalized
                activeProfileID = savedProfiles[matchIdx].id
            } else {
                let entry = SavedRadioProfile(connection: normalized)
                savedProfiles.append(entry)
                activeProfileID = entry.id
            }
        }

        let cleaned = ConnectionStore.deduplicated(savedProfiles, preferredActiveID: activeProfileID)
        savedProfiles = cleaned.profiles
        activeProfileID = cleaned.activeProfileID

        try persistCatalog()
    }

    func selectSavedProfile(_ profile: SavedRadioProfile, connectImmediately: Bool) async {
        activeProfileID = profile.id
        savedConnection = profile.connection
        try? persistCatalog()
        if connectImmediately {
            await connect(using: profile.connection)
        }
    }

    func deleteSavedProfile(id: UUID) throws {
        savedProfiles.removeAll { $0.id == id }
        if activeProfileID == id {
            if let first = savedProfiles.first {
                activeProfileID = first.id
                savedConnection = first.connection
            } else {
                activeProfileID = nil
            }
        }
        try persistCatalog()
    }

    func clearSavedCredentials() throws {
        savedConnection = SavedConnection(profile: savedConnection.profile)
        savedProfiles.removeAll()
        activeProfileID = nil
        try connectionStore.clear()
    }

    private func persistCatalog() throws {
        let catalog = SavedConnectionCatalog(
            activeProfileID: activeProfileID,
            activeConnection: savedConnection,
            profiles: savedProfiles
        )
        try connectionStore.saveCatalog(catalog)
    }

    // MARK: - VFO, Presets & Step Tuning

    func setFrequencyHz(_ hz: UInt64) async {
        pendingFrequencyHz = nil
        frequencyFlushTask?.cancel()
        frequencyFlushTask = nil
        do { try await client.setFrequencyHz(hz) }
        catch { reportActionError(error) }
    }

    func cycleTuningStep() {
        tuningStep = tuningStep.next
    }

    func stepFrequency(direction: Int) {
        let baseHz = displayedFrequencyHz
        guard state.phase.hasOpenSession, baseHz > 0 else { return }
        let profile = savedConnection.profile
        let nextHz = FrequencyInput.step(
            baseHz,
            by: tuningStep,
            direction: direction,
            minHz: profile.minFrequencyHz,
            maxHz: profile.maxFrequencyHz
        )
        guard nextHz != baseHz else { return }
        pendingFrequencyHz = nextHz
        if frequencyFlushTask == nil {
            frequencyFlushTask = Task { @MainActor [weak self] in
                await self?.flushPendingFrequency()
            }
        }
    }

    private func flushPendingFrequency() async {
        defer { frequencyFlushTask = nil }
        while let target = pendingFrequencyHz {
            guard !Task.isCancelled, state.phase.hasOpenSession else {
                pendingFrequencyHz = nil
                return
            }
            do {
                try await client.setFrequencyHz(target)
            } catch {
                pendingFrequencyHz = nil
                reportActionError(error)
                return
            }
            if pendingFrequencyHz == target {
                pendingFrequencyHz = nil
            }
        }
    }

    func applyQuickSet(_ item: QuickSet) async {
        guard let hz = FrequencyInput.hertz(fromKHz: item.frequencyKHz) else { return }
        await setFrequencyHz(hz)
        if let mode = item.mode {
            await setOperatingMode(mode, dataMode: item.dataMode, filter: max(1, min(3, item.filter)))
        }
    }

    func isQuickSetActive(_ item: QuickSet) -> Bool {
        guard state.phase.hasOpenSession,
              state.frequencyHz > 0,
              let targetHz = FrequencyInput.hertz(fromKHz: item.frequencyKHz)
        else {
            return false
        }
        let diff = state.frequencyHz >= targetHz ? (state.frequencyHz - targetHz) : (targetHz - state.frequencyHz)
        guard diff <= 500 else { return false }
        if let mode = item.mode {
            return state.unsupportedModeCode == nil && state.mode == mode && state.dataMode == item.dataMode
        }
        return true
    }

    func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async {
        do { try await client.setOperatingMode(mode, dataMode: dataMode, filter: filter) }
        catch { reportActionError(error) }
    }

    // MARK: - Front End, DSP, RF Gain & Compressor

    func toggleReceiveMute() {
        audio.isReceiveMuted.toggle()
    }

    func cyclePreamp() async {
        let supportsP2 = savedConnection.profile.supportsPreamp2(atFrequencyHz: state.frequencyHz)
        let target = state.preamp.next(supportsPreamp2: supportsP2)
        await setPreamp(target)
    }

    func setPreamp(_ mode: PreampMode) async {
        do { try await client.setPreamp(mode) }
        catch { reportActionError(error) }
    }

    func toggleAttenuator() async {
        do { try await client.setAttenuator(!state.attenuatorEnabled) }
        catch { reportActionError(error) }
    }

    func toggleNoiseBlanker() async {
        do { try await client.setNoiseBlanker(!state.noiseBlankerEnabled) }
        catch { reportActionError(error) }
    }

    func setNoiseBlankerLevelPercent(_ percent: Int) async {
        do { try await client.setNoiseBlankerLevelPercent(percent) }
        catch { reportActionError(error) }
    }

    func toggleNoiseReduction() async {
        do { try await client.setNoiseReduction(!state.noiseReductionEnabled) }
        catch { reportActionError(error) }
    }

    func setNoiseReductionLevelPercent(_ percent: Int) async {
        do { try await client.setNoiseReductionLevelPercent(percent) }
        catch { reportActionError(error) }
    }

    func toggleAutoNotch() async {
        do { try await client.setAutoNotch(!state.autoNotchEnabled) }
        catch { reportActionError(error) }
    }

    func toggleCompressor() async {
        do { try await client.setCompressor(!state.compressorEnabled) }
        catch { reportActionError(error) }
    }

    func setRFGainPercent(_ percent: Int) async {
        do { try await client.setRFGainPercent(percent) }
        catch { reportActionError(error) }
    }

    func setRFPowerPercent(_ percent: Int) async {
        do { try await client.setRFPowerPercent(percent) }
        catch { reportActionError(error) }
    }

    // MARK: - VFO A/B, Split, Duplex & CTCSS Tone

    func selectVFO(_ slot: VFOSlot) async {
        do { try await client.selectVFO(slot) }
        catch { reportActionError(error) }
    }

    func equalizeVFOs() async {
        do { try await client.equalizeVFOs() }
        catch { reportActionError(error) }
    }

    func swapVFOs() async {
        do { try await client.swapVFOs() }
        catch { reportActionError(error) }
    }

    func setSplitDuplex(_ mode: SplitDuplexMode) async {
        do { try await client.setSplitDuplex(mode) }
        catch { reportActionError(error) }
    }

    func setRepeaterToneMode(_ mode: RepeaterToneMode) async {
        do { try await client.setRepeaterToneMode(mode) }
        catch { reportActionError(error) }
    }

    func setRepeaterToneTenthsHz(_ tenthsHz: UInt16) async {
        do { try await client.setRepeaterToneTenthsHz(tenthsHz) }
        catch { reportActionError(error) }
    }

    func setModulationManagement(_ path: ModulationPath, enabled: Bool) async {
        let key = (path == .data) ? Self.manageDataModKey : Self.manageVoiceModKey
        defaults.set(enabled, forKey: key)
        do { try await client.setModulationManagement(path, enabled: enabled) }
        catch { reportActionError(error) }
    }

    func modulationRestoreTarget(for path: ModulationPath, profile: RadioProfile? = nil) -> UInt8 {
        let activeProfile = profile ?? savedConnection.profile
        let key = Self.restoreKey(for: path, profile: activeProfile)
        if let raw = defaults.object(forKey: key) as? Int {
            let value = UInt8(clamping: raw)
            if activeProfile.selectableRestoreModValues.contains(value) {
                return value
            }
        }
        return activeProfile.micUSBModValue
    }

    func setModulationRestoreTarget(_ path: ModulationPath, source: UInt8, profile: RadioProfile? = nil) async {
        let activeProfile = profile ?? savedConnection.profile
        let sanitized = activeProfile.selectableRestoreModValues.contains(source)
            ? source
            : activeProfile.micUSBModValue
        defaults.set(Int(sanitized), forKey: Self.restoreKey(for: path, profile: activeProfile))
        await client.setModulationRestoreTarget(path, source: sanitized)
    }

    private static func restoreKey(for path: ModulationPath, profile: RadioProfile) -> String {
        let prefix = (path == .data) ? restoreDataModKeyPrefix : restoreVoiceModKeyPrefix
        return "\(prefix)\(profile.rawValue)"
    }

    // MARK: - PTT, Tune & Recording

    func setArmed(_ armed: Bool) async {
        if armed {
            guard canArmVoice else {
                let reason = pttAvailabilityHint ?? "Audio not ready for transmit."
                appendLog(reason, isError: true)
                return
            }
            if audio.isPlaybackOnly {
                await audio.start(playbackOnly: false)
            }
            guard audio.isRunning, !audio.isPlaybackOnly, audio.microphoneAvailable else {
                let reason = pttAvailabilityHint ?? "Microphone audio session unavailable."
                appendLog(reason, isError: true)
                return
            }
            do { try await client.setPTTArmed(true) }
            catch {
                reportActionError(error)
                if state.phase.hasOpenSession && !audio.isPlaybackOnly {
                    await audio.start(playbackOnly: true)
                }
            }
        } else {
            await disarmAndStopTx(reason: "Disarmed")
        }
    }

    func startPTT() async {
        guard isArmed, canArmVoice else { return }
        micPeakLevel = 0
        micClipped = false
        audio.discardReceiveBuffer()
        let generation = audio.startCapture()
        activeCaptureGeneration = generation
        do {
            try await client.startPTT()
            startTxCountdown()
        } catch {
            audio.stopCapture()
            activeCaptureGeneration = nil
            reportActionError(error)
        }
    }

    func stopPTT(reason: String = "Released", forceRadioUnkey: Bool = false) async {
        audio.stopCapture()
        activeCaptureGeneration = nil
        stopTxCountdown()
        await client.stopPTT(reason: reason, forceRadioUnkey: forceRadioUnkey)
    }

    func emergencyStop() async {
        audio.stopCapture()
        activeCaptureGeneration = nil
        stopTxCountdown()
        await client.stopPTT(reason: "Emergency STOP", forceRadioUnkey: true)
        await client.cancelTune()
        try? await client.setPTTArmed(false)
        appendLog("Emergency STOP triggered.", isError: false)
    }

    func runTune(_ kind: TuneKind) async {
        await disarmAndStopTx(reason: "Tuning started")
        do { try await client.runTune(kind) }
        catch { reportActionError(error) }
    }

    func cancelTune() async { await client.cancelTune() }

    func toggleRecording() async {
        if recording.isRecording {
            await recording.stop()
        } else if state.phase.hasOpenSession {
            await recording.start(frequencyHz: state.frequencyHz, mode: state.operatingModeDisplay)
        }
        syncLiveActivity()
    }

    func setRecordingFromIntent(_ shouldRecord: Bool, sessionID: UUID?) async {
        guard state.phase.hasOpenSession else { return }
        if let sessionID, sessionID != activeSessionID { return }
        if shouldRecord && !recording.isRecording {
            await recording.start(frequencyHz: state.frequencyHz, mode: state.operatingModeDisplay)
        } else if !shouldRecord && recording.isRecording {
            await recording.stop()
        }
        syncLiveActivity()
    }

    func handleScenePhase(_ phase: ScenePhase) async {
        currentScenePhase = phase
        let nowActive = (phase == .active)
        sceneActive = nowActive
        syncIdleTimer()
        if !nowActive {
            await disarmAndStopTx(reason: "App inactive")
            if phase == .inactive,
               state.phase.hasOpenSession,
               audio.isRunning,
               !audio.isPlaybackOnly {
                await audio.start(playbackOnly: true)
            }
        } else {
            endBackgroundTask()
            if state.phase.hasOpenSession, !audio.isRunning {
                await audio.start(playbackOnly: !isArmed)
            }
        }
        syncLiveActivity()
    }

    func disarmForUIInteraction(reason: String) {
        guard isArmed || state.isTransmitting || state.isTuning else { return }
        Task { await disarmAndStopTx(reason: reason) }
    }

    func markLogRead() { unreadErrorCount = 0 }

    func updateQuickSet(_ item: QuickSet) {
        guard let idx = quickSets.firstIndex(where: { $0.id == item.id }) else { return }
        quickSets[idx] = item
    }

    private func disarmAndStopTx(reason: String) async {
        audio.stopCapture()
        activeCaptureGeneration = nil
        consecutiveTxAudioSendFailures = 0
        stopTxCountdown()
        if state.isTransmitting {
            await client.stopPTT(reason: reason, forceRadioUnkey: false)
        }
        if state.isTuning {
            await client.cancelTune()
        }
        if state.isPTTArmed {
            try? await client.setPTTArmed(false)
        }
        if state.phase.hasOpenSession,
           audio.isRunning,
           !audio.isPlaybackOnly,
           currentScenePhase != .background {
            await audio.start(playbackOnly: true)
        }
    }

    private func startEventLoops() {
        let clientEvents = client.events
        streamTasks.append(Task { [weak self] in
            for await event in clientEvents {
                guard let self else { return }
                self.handleClientEvent(event)
            }
        })

        let rxFrames = client.rxAudioFrames
        streamTasks.append(Task { [weak self] in
            for await pcm in rxFrames {
                guard let self else { return }
                self.recording.enqueue(pcm)
                if !self.state.isTransmitting {
                    self.audio.enqueueReceive(pcm)
                }
            }
        })

        let micFrames = audio.microphoneFrames
        streamTasks.append(Task { [weak self] in
            for await (generation, data) in micFrames {
                guard let self else { return }
                guard self.state.isTransmitting, generation == self.activeCaptureGeneration else { continue }
                do {
                    try await self.client.sendTxPCM48kMono16(data)
                    self.consecutiveTxAudioSendFailures = 0
                } catch {
                    self.consecutiveTxAudioSendFailures += 1
                    if self.consecutiveTxAudioSendFailures >= Self.maxConsecutiveTxAudioFailures {
                        self.consecutiveTxAudioSendFailures = 0
                        let message = "TX audio send failed: \(error.localizedDescription)"
                        self.appendLog(message, isError: true)
                        self.activeErrorBanner = message
                        await self.disarmAndStopTx(reason: "TX audio stream failed")
                    }
                }
            }
        })

        let micLevels = audio.microphoneLevels
        streamTasks.append(Task { [weak self] in
            for await (generation, peak, clipped) in micLevels {
                guard let self else { return }
                if generation == self.activeCaptureGeneration {
                    self.micPeakLevel = peak
                    self.micClipped = clipped
                }
            }
        })

        let audioEvents = audio.events
        streamTasks.append(Task { [weak self] in
            for await event in audioEvents {
                guard let self else { return }
                await self.handleAudioEvent(event)
            }
        })
    }

    private func handleClientEvent(_ event: RadioClientEvent) {
        switch event {
        case .stateChanged(let newState):
            let wasOpen = state.phase.hasOpenSession
            state = newState
            if !newState.phase.hasOpenSession {
                pendingFrequencyHz = nil
                frequencyFlushTask?.cancel()
                frequencyFlushTask = nil
            }
            if !newState.isTransmitting {
                audio.stopCapture()
                activeCaptureGeneration = nil
                consecutiveTxAudioSendFailures = 0
                stopTxCountdown()
            }
            if !newState.phase.hasOpenSession && wasOpen {
                liveActivity.end()
            } else {
                syncLiveActivity()
            }
            syncIdleTimer()
        case .log(let message):
            appendLog(message, isError: false)
        case .error(let err):
            let message = err.localizedDescription
            appendLog(message, isError: true)
            activeErrorBanner = message
        case .pttAutoStopped(let reason):
            audio.stopCapture()
            activeCaptureGeneration = nil
            consecutiveTxAudioSendFailures = 0
            stopTxCountdown()
            appendLog("PTT stopped: \(reason)", isError: false)
        }
    }

    private func handleAudioEvent(_ event: AudioSessionEvent) async {
        switch event {
        case .activated:
            syncLiveActivity()
        case .interrupted(let reason, let appWasSuspended):
            appendLog("Audio interrupted: \(reason)", isError: true)
            await disarmAndStopTx(reason: "Audio interrupted")
            if appWasSuspended && currentScenePhase == .background && state.phase.hasOpenSession {
                beginBackgroundDisconnect()
            }
        case .resumptionRecommended(let shouldResume):
            if shouldResume && state.phase.hasOpenSession {
                endBackgroundTask()
                if sceneActive || !audio.isRunning {
                    await audio.start(playbackOnly: !isArmed || !sceneActive)
                }
            }
        case .routeChanged(let reason, let routeDescription, _, _):
            appendLog("Audio route changed: \(routeDescription) (\(reason))", isError: false)
            await disarmAndStopTx(reason: "Audio route changed")
            if state.phase.hasOpenSession && (sceneActive || audio.isRunning) {
                await audio.start(playbackOnly: !isArmed || !sceneActive)
            }
        case .configurationChanged, .mediaServicesReset:
            await disarmAndStopTx(reason: "Audio engine reset")
            if state.phase.hasOpenSession && (sceneActive || audio.isRunning) {
                await audio.start(playbackOnly: !isArmed || !sceneActive)
            }
        case .error(let message):
            appendLog(message, isError: true)
            await disarmAndStopTx(reason: "Audio error")
        }
    }

    private func syncIdleTimer() {
        let shouldKeepAwake = keepScreenAwake
            && sceneActive
            && (state.phase == .connecting || state.phase.hasOpenSession)
        UIApplication.shared.isIdleTimerDisabled = shouldKeepAwake
    }

    private func beginBackgroundDisconnect() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIBackgroundTaskIdentifier.invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "IcomRemoteDisconnect") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTask()
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.disconnect()
        }
    }

    private func endBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    private func syncLiveActivity() {
        liveActivity.sync(
            sessionID: activeSessionID,
            radioName: state.connectedRadioName.isEmpty ? savedConnection.displayTitle : state.connectedRadioName,
            state: state,
            isRecording: recording.isRecording,
            recordingStartDate: recording.recordingStartDate,
            canRecord: state.phase.hasOpenSession
        )
    }

    private func startTxCountdown() {
        txCountdownTask?.cancel()
        txRemainingSeconds = maxTxSeconds
        txCountdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.state.isTransmitting else { return }
                self.txRemainingSeconds = max(0, self.txRemainingSeconds - 1)
            }
        }
    }

    private func stopTxCountdown() {
        txCountdownTask?.cancel()
        txCountdownTask = nil
        txRemainingSeconds = maxTxSeconds
    }

    private func reportActionError(_ error: any Error) {
        let message = error.localizedDescription
        appendLog(message, isError: true)
        activeErrorBanner = message
    }

    private func appendLog(_ message: String, isError: Bool) {
        let entry = RadioLogEntry(timestamp: .now, isError: isError, message: message)
        logEntries.append(entry)
        if isError { unreadErrorCount += 1 }
        if logEntries.count > Self.maxLogEntries {
            logEntries.removeFirst(logEntries.count - Self.maxLogEntries)
            logExportText = logEntries.map { formatLogLine($0) }.joined(separator: "\n")
        } else {
            let line = formatLogLine(entry)
            logExportText = logExportText.isEmpty ? line : "\(logExportText)\n\(line)"
        }
    }

    private func formatLogLine(_ entry: RadioLogEntry) -> String {
        "\(isoFormatter.string(from: entry.timestamp)) [\(entry.isError ? "ERR" : "INF")] \(entry.message)"
    }
}
