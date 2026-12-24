// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IcomAudio
import IcomProtocol
import Observation
import Security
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
        QuickSet(id: 14, label: "70cm", frequencyKHz: "432100", mode: .usb),
        QuickSet(id: 15, label: "160m", frequencyKHz: "1900", mode: .lsb),
        QuickSet(id: 16, label: "40m CW", frequencyKHz: "7030", mode: .cw),
        QuickSet(id: 17, label: "20m CW", frequencyKHz: "14060", mode: .cw),
        QuickSet(id: 18, label: "15m FT8", frequencyKHz: "21074", mode: .usb, dataMode: true),
        QuickSet(id: 19, label: "6m FT8", frequencyKHz: "50313", mode: .usb, dataMode: true),
        QuickSet(id: 20, label: "2m FM", frequencyKHz: "146520", mode: .fm)
    ]
}

/// How much receive audio to queue against network jitter, in milliseconds.
enum ReceiveBufferSize: Int, CaseIterable, Identifiable, Sendable {
    case low = 100
    case normal = 250
    case high = 500

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        }
    }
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
    private static let receiveBufferKey = "icom.audio.receiveBufferMs"
    private static let receiveVolumeKey = "icom.audio.receiveVolume"
    private static let themeKey = "icom.display.theme"
    private static let keepScreenAwakeKey = "icom.display.keepScreenAwake"
    private static let manageDataModKey = "icom.mod.manageData"
    private static let manageVoiceModKey = "icom.mod.manageVoice"
    private static let restoreDataModKeyPrefix = "icom.mod.restoreData."
    private static let restoreVoiceModKeyPrefix = "icom.mod.restoreVoice."
    private static let clientNameKey = "icom.client.installName"
    private static let maxLogEntries = 500
    private static let reconnectWindow: Duration = .seconds(600)
    private static let maxReconnectDelay: Duration = .seconds(30)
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
    var receiveBuffer: ReceiveBufferSize {
        didSet {
            defaults.set(receiveBuffer.rawValue, forKey: Self.receiveBufferKey)
            audio.receiveBufferMilliseconds = receiveBuffer.rawValue
        }
    }
    var receiveVolume: Double {
        didSet {
            defaults.set(receiveVolume, forKey: Self.receiveVolumeKey)
            audio.receiveVolume = receiveVolume
        }
    }
    var themeID: String {
        didSet { defaults.set(themeID, forKey: Self.themeKey) }
    }
    var theme: Theme { Theme.named(themeID) }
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
    /// Shown by the mode and filter pickers until the radio confirms or refuses the change.
    private(set) var pendingMode: RadioMode?
    private(set) var pendingFilter: Int?

    /// The attempt in progress while reconnecting after a dropped link, else nil.
    private(set) var reconnectAttempt: Int?
    /// The model of the radio in use, which can differ from the profile selected in Settings.
    private var sessionProfile: RadioProfile?

    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var lastTarget: SavedConnection?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var catalogLoaded = false
    @ObservationIgnored private var captureGate = TransmitCaptureGate()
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
    /// nil when the radio is in a mode the app can't select.
    var displayedMode: RadioMode? { pendingMode ?? (state.unsupportedModeCode == nil ? state.mode : nil) }
    var displayedFilter: Int { pendingFilter ?? state.filter }

    var radioProfile: RadioProfile {
        isSessionActive ? (sessionProfile ?? savedConnection.profile) : savedConnection.profile
    }
    /// Connected, connecting or reconnecting.
    var isSessionActive: Bool { state.phase.hasOpenSession || isConnecting }
    var isConnecting: Bool { state.phase == .connecting || reconnectAttempt != nil }
    var statusText: String {
        guard let reconnectAttempt, !state.phase.hasOpenSession else { return state.statusMessage }
        return "Reconnecting (attempt \(reconnectAttempt))…"
    }

    /// Short status for the header; error details go in the banner.
    var headerStatusText: String {
        switch state.phase {
        case .ready, .transmitting, .tuning:
            let label = switch state.phase {
            case .transmitting: "Transmitting"
            case .tuning: "Tuning"
            default: state.statusMessage.hasPrefix("Connected") ? "Connected" : state.statusMessage
            }
            return "\(label) · \(state.rttMilliseconds) ms"
        case .failed where reconnectAttempt == nil:
            return "Not connected"
        default:
            return statusText
        }
    }

    var canArmVoice: Bool {
        state.phase.hasOpenSession
            && !audio.isPlayingRecording
            && sceneActive
            && (!audio.isRunning || audio.microphoneAvailable)
            && !audio.isAirPlayOutput
            && state.unsupportedModeCode == nil
            && state.mode.supportsVoicePTT
            && !state.isTuning
            && !state.transmitUncertain
    }

    var pttAvailabilityHint: String? {
        if !state.phase.hasOpenSession { return "Connect to a radio to transmit." }
        if audio.isPlayingRecording { return "Stop the recording to transmit." }
        if !sceneActive { return "Return app to foreground to transmit." }
        if audio.isAirPlayOutput { return "AirPlay output is receive-only. Switch route to transmit." }
        if audio.isRunning && !audio.microphoneAvailable { return "Microphone unavailable on current audio route." }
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

        let catalog: SavedConnectionCatalog
        do {
            catalog = try connectionStore.loadCatalog()
            self.catalogLoaded = true
        } catch {
            // Retried when the app becomes active; until then nothing may be saved over it.
            catalog = SavedConnectionCatalog()
        }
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

        let receiveBuffer = ReceiveBufferSize(rawValue: defaults.integer(forKey: Self.receiveBufferKey)) ?? .normal
        self.receiveBuffer = receiveBuffer
        self.audio.receiveBufferMilliseconds = receiveBuffer.rawValue

        let receiveVolume = min(max(defaults.object(forKey: Self.receiveVolumeKey) as? Double ?? 1, 0), 1)
        self.receiveVolume = receiveVolume
        self.audio.receiveVolume = receiveVolume
        self.themeID = defaults.string(forKey: Self.themeKey) ?? Theme.system.id

        let storedGain = defaults.object(forKey: Self.txGainKey) as? Double ?? 0.0
        let clampedGain = min(max(storedGain, TransmitAudioGain.minDecibels), TransmitAudioGain.maxDecibels)
        self.transmitGainDB = clampedGain
        self.audio.transmitGainDB = clampedGain

        if let data = defaults.data(forKey: Self.quickSetsKey),
           let decoded = try? JSONDecoder().decode([QuickSet].self, from: data),
           !decoded.isEmpty {
            if decoded.count == QuickSet.defaults.count {
                self.quickSets = decoded
            } else if decoded.count < QuickSet.defaults.count {
                let existingIDs = Set(decoded.map(\.id))
                let extras = QuickSet.defaults.dropFirst(decoded.count).enumerated().map { offset, item in
                    if !existingIDs.contains(item.id) {
                        return item
                    }
                    let nextID = (existingIDs.max() ?? -1) + 1 + offset
                    return QuickSet(
                        id: nextID,
                        label: item.label,
                        frequencyKHz: item.frequencyKHz,
                        mode: item.mode,
                        dataMode: item.dataMode,
                        filter: item.filter
                    )
                }
                let migrated = decoded + extras
                self.quickSets = migrated
                if let encoded = try? JSONEncoder().encode(migrated) {
                    defaults.set(encoded, forKey: Self.quickSetsKey)
                }
            } else {
                self.quickSets = QuickSet.defaults
            }
        } else {
            self.quickSets = QuickSet.defaults
        }

        let initialManageData = defaults.object(forKey: Self.manageDataModKey) as? Bool ?? true
        let initialManageVoice = defaults.object(forKey: Self.manageVoiceModKey) as? Bool ?? true
        self.state.managesDataMod = initialManageData
        self.state.managesVoiceMod = initialManageVoice

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-screenshotDemo") {
            applyScreenshotDemoState()
            return
        }
        #endif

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

    #if DEBUG
    private func applyScreenshotDemoState() {
        let shack7300 = SavedRadioProfile(
            id: UUID(),
            connection: SavedConnection(
                name: "Shack 7300",
                host: "192.168.1.50",
                username: "operator",
                password: "demo-pass",
                profile: .ic7300mk2
            )
        )
        let portable705 = SavedRadioProfile(
            id: UUID(),
            connection: SavedConnection(
                name: "Portable 705",
                host: "192.168.1.55",
                username: "operator",
                password: "demo-pass",
                profile: .ic705
            )
        )
        self.savedProfiles = [shack7300, portable705]
        self.activeProfileID = shack7300.id
        self.savedConnection = shack7300.connection
        self.quickSets = QuickSet.defaults
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-screenshotTheme"), index + 1 < arguments.count {
            self.themeID = arguments[index + 1]
        }

        var demo = RadioState()
        demo.phase = .ready
        demo.connectedRadioName = "IC-7300MK2"
        demo.frequencyHz = 14_074_000
        demo.mode = .usb
        demo.dataMode = true
        demo.filter = 1
        demo.filterWidthIndex = 34
        demo.preamp = .preamp1
        demo.noiseBlankerEnabled = true
        demo.noiseBlankerLevelPercent = 40
        demo.noiseReductionEnabled = true
        demo.noiseReductionLevelPercent = 55
        demo.rfGainPercent = 85
        demo.rfGainRaw = 217
        demo.rfPowerPercent = 35
        demo.rfPowerRaw = 89
        demo.sMeterRaw = 148
        demo.outputPowerRaw = 0
        demo.swrRaw = 0
        demo.hasTxMeters = false
        demo.activeVFO = .vfoA
        demo.splitDuplexMode = .off
        demo.repeaterToneMode = .off
        demo.repeaterToneTenthsHz = 885
        demo.dataModSource = 0x05
        demo.voiceModSource = 0x01
        demo.managesDataMod = true
        demo.managesVoiceMod = true
        demo.rttMilliseconds = 4
        demo.statusMessage = "Connected · 192.168.1.50"
        if arguments.contains("-screenshot705") {
            self.activeProfileID = portable705.id
            self.savedConnection = portable705.connection
            demo.connectedRadioName = "IC-705"
            demo.frequencyHz = 145_500_000
            demo.mode = .fm
            demo.dataMode = false
        }
        self.state = demo
        self.logEntries = [
            RadioLogEntry(timestamp: Date().addingTimeInterval(-90), isError: false, message: "Connected to IC-7300MK2 (4 ms RTT)"),
            RadioLogEntry(timestamp: Date().addingTimeInterval(-45), isError: false, message: "Quick Tune: 20m FT8 (14,074.00 kHz USB-D)")
        ]
    }
    #endif

    // MARK: - Connection, Saved Radios & Remote Power

    func connect(using connection: SavedConnection? = nil) async {
        await performConnect(using: connection, wakeRadio: false)
    }

    func wakeAndConnect(using connection: SavedConnection? = nil) async {
        await performConnect(using: connection, wakeRadio: true)
    }

    private func performConnect(using connection: SavedConnection?, wakeRadio: Bool) async {
        cancelReconnect()
        let target = connection ?? savedConnection
        clearErrorBanner()
        if let connection {
            do {
                try saveCredentials(connection, asNewProfile: false)
            } catch {
                reportActionError(error, prefix: "Could not save credentials to Keychain: ")
            }
        }
        if recording.isRecording { await recording.stop() }
        if let error = await openSession(target, wakeRadio: wakeRadio) {
            reportActionError(error)
        }
    }

    /// Opens a session. Returns nil on success or when superseded, otherwise the failure.
    private func openSession(_ target: SavedConnection, wakeRadio: Bool, isRetry: Bool = false) async -> (any Error)? {
        let session = UUID()
        activeSessionID = session
        lastTarget = target
        sessionProfile = target.profile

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
        if !isRetry || !audio.isRunning || !audio.isPlaybackOnly {
            await audio.start(playbackOnly: true)
        }
        guard activeSessionID == session else { return nil }
        do {
            // A separate task, so cancelling the reconnect loop leaves teardown to `client.disconnect()`.
            let client = self.client
            try await Task {
                if wakeRadio {
                    try await client.wakeAndConnect(config: config)
                } else {
                    try await client.connect(config: config)
                }
            }.value
            return nil
        } catch {
            guard activeSessionID == session else { return nil }
            // While retrying, running audio is what keeps the app alive in the background.
            if !isRetry {
                await audio.stop()
                liveActivity.end()
            }
            return error
        }
    }

    /// Retries with backoff after a dropped link. Voice always comes back disarmed.
    private func beginReconnect() {
        guard reconnectTask == nil, let target = lastTarget else { return }
        reconnectAttempt = 1
        syncIdleTimer()
        reconnectTask = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: Self.reconnectWindow)
            var delay: Duration = .seconds(1)
            while true {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                let error = await self.openSession(target, wakeRadio: false, isRetry: true)
                guard !Task.isCancelled else { return }

                if let error, !Self.isPermanent(error), ContinuousClock.now < deadline {
                    self.reconnectAttempt = (self.reconnectAttempt ?? 0) + 1
                    delay = min(delay * 2, Self.maxReconnectDelay)
                    continue
                }
                self.reconnectTask = nil
                self.reconnectAttempt = nil
                if let error {
                    self.reportActionError(error, prefix: "Reconnect stopped: ")
                    await self.audio.stop()
                    self.liveActivity.end()
                } else {
                    self.appendLog("Reconnected.", isError: false)
                }
                self.syncIdleTimer()
                return
            }
        }
    }

    private static func isPermanent(_ error: any Error) -> Bool {
        switch error as? RadioClientError {
        case .authenticationFailed, .invalidCredentials, .radioBusy: true
        default: false
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = nil
    }

    func disconnect() async {
        cancelReconnect()
        let session = UUID()
        activeSessionID = session
        await disarmAndStopTx(reason: "Disconnected")
        if recording.isRecording { await recording.stop() }
        await client.disconnect()
        await finishDisconnect(session)
    }

    func powerOffRadio() async {
        cancelReconnect()
        let session = UUID()
        activeSessionID = session
        await disarmAndStopTx(reason: "Radio standby")
        if recording.isRecording { await recording.stop() }
        do {
            try await client.powerOffAndDisconnect()
            appendLog("Radio placed in standby.", isError: false)
        } catch {
            reportActionError(error)
            await client.disconnect()
        }
        await finishDisconnect(session)
    }

    private func finishDisconnect(_ session: UUID) async {
        // A newer connect owns the audio session now.
        if activeSessionID == session {
            await audio.stop()
            liveActivity.end()
        }
        endBackgroundTask()
        syncIdleTimer()
    }

    func saveCredentials(_ connection: SavedConnection, asNewProfile: Bool = false) throws {
        try reloadCatalogIfNeeded()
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
                // Forget the credentials too, not just the list entry.
                activeProfileID = nil
                savedConnection = SavedConnection(profile: savedConnection.profile)
            }
        }
        try persistCatalog()
    }

    func clearSavedCredentials() throws {
        savedConnection = SavedConnection(profile: savedConnection.profile)
        savedProfiles.removeAll()
        activeProfileID = nil
        try connectionStore.clear()
        catalogLoaded = true
    }

    /// Loads saved radios if they were unreadable at launch.
    private func reloadCatalogIfNeeded() throws {
        guard !catalogLoaded else { return }
        let catalog = try connectionStore.loadCatalog()
        catalogLoaded = true
        savedConnection = catalog.activeConnection
        savedProfiles = catalog.profiles
        activeProfileID = catalog.activeProfileID
    }

    private func persistCatalog() throws {
        guard catalogLoaded else {
            throw ConnectionStoreError.keychainStatus(errSecInteractionNotAllowed)
        }
        let catalog = SavedConnectionCatalog(
            activeProfileID: activeProfileID,
            activeConnection: savedConnection,
            profiles: savedProfiles
        )
        try connectionStore.saveCatalog(catalog)
    }

    // MARK: - VFO, Presets & Step Tuning

    @discardableResult
    func setFrequencyHz(_ hz: UInt64) async -> Bool {
        pendingFrequencyHz = nil
        frequencyFlushTask?.cancel()
        frequencyFlushTask = nil
        do {
            try await client.setFrequencyHz(hz)
            return true
        } catch {
            reportActionError(error)
            return false
        }
    }

    func cycleTuningStep() {
        tuningStep = tuningStep.next
    }

    func stepFrequency(direction: Int) {
        let baseHz = displayedFrequencyHz
        guard state.phase.hasOpenSession, baseHz > 0 else { return }
        let nextHz = radioProfile.step(baseHz, by: tuningStep, direction: direction)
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

    func canTune(_ item: QuickSet) -> Bool {
        guard let hz = FrequencyInput.hertz(fromKHz: item.frequencyKHz), radioProfile.canReceive(hz) else { return false }
        return item.mode.map(radioProfile.supportedModes.contains) ?? true
    }

    func applyQuickSet(_ item: QuickSet) async {
        guard canTune(item), let hz = FrequencyInput.hertz(fromKHz: item.frequencyKHz) else { return }
        guard await setFrequencyHz(hz) else { return }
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
        pendingMode = mode
        pendingFilter = filter
        do {
            try await client.setOperatingMode(mode, dataMode: dataMode, filter: filter)
            // The confirming state event may still be queued; don't flash the old mode meanwhile.
            state.mode = mode
            state.unsupportedModeCode = nil
            state.filter = filter
        } catch {
            reportActionError(error)
        }
        // A newer tap owns the pickers now.
        if pendingMode == mode, pendingFilter == filter {
            pendingMode = nil
            pendingFilter = nil
        }
    }

    // MARK: - Front End, DSP, RF Gain & Compressor

    func toggleReceiveMute() {
        audio.isReceiveMuted.toggle()
    }

    func cyclePreamp() async {
        let supportsP2 = radioProfile.supportsPreamp2(atFrequencyHz: state.frequencyHz)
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
        let activeProfile = profile ?? radioProfile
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
        let activeProfile = profile ?? radioProfile
        let sanitized = activeProfile.selectableRestoreModValues.contains(source)
            ? source
            : activeProfile.micUSBModValue
        defaults.set(Int(sanitized), forKey: Self.restoreKey(for: path, profile: activeProfile))
        // Settings can edit another model's default; source numbers differ between models.
        if activeProfile == radioProfile {
            await client.setModulationRestoreTarget(path, source: sanitized)
        }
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
            if !audio.isRunning || audio.isPlaybackOnly {
                await audio.start(playbackOnly: false)
            }
            guard audio.isRunning, !audio.isPlaybackOnly, audio.microphoneAvailable else {
                let reason = pttAvailabilityHint ?? "Microphone audio session unavailable."
                appendLog(reason, isError: true)
                if state.phase.hasOpenSession && !audio.isRunning {
                    await audio.start(playbackOnly: true)
                }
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
        captureGate.begin()
        do {
            try await client.startPTT()
            guard activeCaptureGeneration == generation else {
                // Released while keying. The client handles this too; never rely on one check for TX.
                await client.stopPTT(reason: "Released", forceRadioUnkey: false)
                return
            }
            startTxCountdown()
        } catch {
            if activeCaptureGeneration == generation { endCapture() }
            reportActionError(error)
        }
    }

    func stopPTT(reason: String = "Released", forceRadioUnkey: Bool = false) async {
        endCapture()
        await client.stopPTT(reason: reason, forceRadioUnkey: forceRadioUnkey)
    }

    private func endCapture() {
        captureGate.end()
        audio.stopCapture()
        activeCaptureGeneration = nil
        consecutiveTxAudioSendFailures = 0
        stopTxCountdown()
    }

    func emergencyStop() async {
        endCapture()
        await client.cancelTune()
        await client.stopPTT(reason: "Emergency STOP", forceRadioUnkey: true)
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
        if let error = recording.recordingError {
            appendLog("Recording: \(error)", isError: true)
            showErrorBanner("Recording: \(error)")
        }
        syncLiveActivity()
    }

    /// Unkeys and disarms, then silences the radio so a saved recording can be heard.
    func beginRecordingPlayback() async {
        audio.isPlayingRecording = true
        await disarmAndStopTx(reason: "Playing a recording")
        await audio.activateForRecordingPlayback()
    }

    func endRecordingPlayback() async {
        guard audio.isPlayingRecording else { return }
        audio.isPlayingRecording = false
        // Gives audio back to other apps when no radio session needs it.
        if !isSessionActive && !audio.isRunning { await audio.stop() }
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
            if currentScenePhase == .inactive,
               state.phase.hasOpenSession,
               audio.isRunning,
               !audio.isPlaybackOnly {
                await audio.start(playbackOnly: true)
            }
        } else {
            endBackgroundTask()
            try? reloadCatalogIfNeeded()
            if state.phase.hasOpenSession, !audio.isRunning {
                await audio.start(playbackOnly: !isArmed)
            }
        }
        syncLiveActivity()
    }

    func handleApplicationWillTerminate() {
        let hasSession = state.phase.hasOpenSession || state.phase == .connecting
        audio.stopForTermination()
        liveActivity.end()
        endBackgroundTask()
        UIApplication.shared.isIdleTimerDisabled = false

        let isRecording = recording.isRecording
        guard hasSession || isRecording else { return }

        // Synchronously wait (within iOS's short termination window) for RS-BA1 CI-V close,
        // token removal, and UDP disconnect packets to flush so the radio releases the session immediately.
        let client = self.client
        let recording = self.recording
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            async let finalized: Void = recording.finalizeForTermination()
            await client.disconnectForTermination()
            await finalized
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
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

    private struct QuickSetsFileEnvelope: Codable {
        let version: Int
        let quickTunes: [QuickSet]
    }

    enum QuickSetsTransferError: LocalizedError {
        case emptyFile
        case invalidFrequency(label: String, frequencyKHz: String)

        var errorDescription: String? {
            switch self {
            case .emptyFile:
                return "The file contains no Quick Tune presets."
            case let .invalidFrequency(label, frequencyKHz):
                return "Preset '\(label)' has a frequency no supported radio receives: '\(frequencyKHz)' kHz."
            }
        }
    }

    func exportQuickSetsJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let envelope = QuickSetsFileEnvelope(version: 1, quickTunes: quickSets)
        return try encoder.encode(envelope)
    }

    @discardableResult
    func importQuickSetsJSON(_ data: Data) throws -> String {
        let decoder = JSONDecoder()
        let rawItems: [QuickSet]
        if let envelope = try? decoder.decode(QuickSetsFileEnvelope.self, from: data) {
            rawItems = envelope.quickTunes
        } else {
            rawItems = try decoder.decode([QuickSet].self, from: data)
        }

        guard !rawItems.isEmpty else {
            throw QuickSetsTransferError.emptyFile
        }

        let targetCount = QuickSet.defaults.count
        let clampedInput = Array(rawItems.prefix(targetCount))
        var validated: [QuickSet] = []
        validated.reserveCapacity(targetCount)

        for (index, item) in clampedInput.enumerated() {
            let trimmedFreq = item.frequencyKHz.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let hz = FrequencyInput.hertz(fromKHz: trimmedFreq),
                  RadioProfile.allCases.contains(where: { $0.canReceive(hz) }) else {
                throw QuickSetsTransferError.invalidFrequency(label: item.label, frequencyKHz: item.frequencyKHz)
            }
            let trimmedLabel = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = trimmedLabel.isEmpty ? trimmedFreq : trimmedLabel
            let resolvedDataMode = (item.mode?.supportsDataMode == true) ? item.dataMode : false
            let resolvedFilter = max(1, min(3, item.filter))
            validated.append(
                QuickSet(
                    id: index,
                    label: resolvedLabel,
                    frequencyKHz: trimmedFreq,
                    mode: item.mode,
                    dataMode: resolvedDataMode,
                    filter: resolvedFilter
                )
            )
        }

        if validated.count < targetCount {
            let existing = quickSets
            for index in validated.count..<targetCount {
                let fallback = index < existing.count ? existing[index] : QuickSet.defaults[index]
                validated.append(
                    QuickSet(
                        id: index,
                        label: fallback.label,
                        frequencyKHz: fallback.frequencyKHz,
                        mode: fallback.mode,
                        dataMode: fallback.dataMode,
                        filter: fallback.filter
                    )
                )
            }
        }

        quickSets = validated
        if rawItems.count > targetCount {
            return "Imported first \(targetCount) of \(rawItems.count) Quick Tunes."
        }
        return "Imported \(clampedInput.count) Quick Tunes."
    }

    private func disarmAndStopTx(reason: String) async {
        endCapture()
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
                        self.showErrorBanner(message)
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
            if captureGate.observe(isTransmitting: newState.isTransmitting) {
                endCapture()
            }
            if newState.phase.hasOpenSession && !wasOpen {
                clearErrorBanner()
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
            reportActionError(err)
        case .linkLost:
            endCapture()
            Task { await handleLinkLost() }
        case .pttAutoStopped(let reason):
            endCapture()
            appendLog("PTT stopped: \(reason)", isError: false)
        }
    }

    private func handleLinkLost() async {
        let session = activeSessionID
        if recording.isRecording { await recording.stop() }
        // A user disconnect or connect during the save takes precedence.
        guard session == activeSessionID, !state.phase.hasOpenSession else { return }
        beginReconnect()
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
            && isSessionActive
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

    private func reportActionError(_ error: any Error, prefix: String = "") {
        if error is CancellationError || (error as? RadioClientError) == .cancelled { return }
        let message = prefix + error.localizedDescription
        appendLog(message, isError: true)
        showErrorBanner(message)
    }

    /// Errors during a session clear themselves; connection failures stay until dismissed or connected.
    private func showErrorBanner(_ message: String) {
        activeErrorBanner = message
        bannerTask?.cancel()
        guard state.phase.hasOpenSession else { return }
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.activeErrorBanner = nil
        }
    }

    func clearErrorBanner() {
        bannerTask?.cancel()
        activeErrorBanner = nil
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
