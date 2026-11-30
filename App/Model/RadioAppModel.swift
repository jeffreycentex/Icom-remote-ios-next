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

    static let defaults: [QuickSet] = [
        QuickSet(id: 0, label: "80m", frequencyKHz: "3900"),
        QuickSet(id: 1, label: "60m", frequencyKHz: "5357"),
        QuickSet(id: 2, label: "40m FT8", frequencyKHz: "7074"),
        QuickSet(id: 3, label: "40m SSB", frequencyKHz: "7200"),
        QuickSet(id: 4, label: "30m", frequencyKHz: "10136"),
        QuickSet(id: 5, label: "20m FT8", frequencyKHz: "14074"),
        QuickSet(id: 6, label: "20m SSB", frequencyKHz: "14200"),
        QuickSet(id: 7, label: "17m", frequencyKHz: "18130"),
        QuickSet(id: 8, label: "15m", frequencyKHz: "21300"),
        QuickSet(id: 9, label: "12m", frequencyKHz: "24940"),
        QuickSet(id: 10, label: "10m FT8", frequencyKHz: "28074"),
        QuickSet(id: 11, label: "10m SSB", frequencyKHz: "28400"),
        QuickSet(id: 12, label: "6m", frequencyKHz: "50125"),
        QuickSet(id: 13, label: "2m", frequencyKHz: "144200"),
        QuickSet(id: 14, label: "70cm", frequencyKHz: "432100")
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
    private static let manageDataModKey = "icom.mod.manageData"
    private static let manageVoiceModKey = "icom.mod.manageVoice"
    private static let maxLogEntries = 500
    private static let maxTxSeconds = 180

    private let client: any RadioClientProtocol
    private let defaults: UserDefaults
    let audio = AudioSessionController()
    let recording = RecordingCoordinator()
    let liveActivity = RadioActivityController()
    let connectionStore = ConnectionStore()

    private(set) var state = RadioState()
    var savedConnection: SavedConnection
    var ic705PowerSource: IC705PowerSource {
        didSet { defaults.set(ic705PowerSource.rawValue, forKey: Self.powerSourceKey) }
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
    private(set) var activeSessionID = UUID()
    private(set) var txRemainingSeconds: Int = maxTxSeconds
    private(set) var micPeakLevel: Float = 0
    private(set) var micClipped: Bool = false
    private(set) var logEntries: [RadioLogEntry] = []
    private(set) var unreadErrorCount: Int = 0
    private(set) var logExportText: String = ""
    private(set) var activeErrorBanner: String?

    @ObservationIgnored private var activeCaptureGeneration: UUID?
    @ObservationIgnored private var txCountdownTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
    @ObservationIgnored private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var isArmed: Bool { state.isPTTArmed }

    var canArmVoice: Bool {
        state.phase.hasOpenSession
            && sceneActive
            && audio.isRunning
            && audio.microphoneAvailable
            && !audio.isAirPlayOutput
            && !state.isTuning
            && !state.transmitUncertain
    }

    var pttAvailabilityHint: String? {
        if !state.phase.hasOpenSession { return "Connect to a radio to transmit." }
        if !sceneActive { return "Return app to foreground to transmit." }
        if audio.isAirPlayOutput { return "AirPlay output is receive-only. Switch route to transmit." }
        if !audio.isRunning { return "Audio engine inactive." }
        if !audio.microphoneAvailable { return "Microphone unavailable on current audio route." }
        if state.isTuning { return "Tuning in progress." }
        if state.transmitUncertain { return "TX state uncertain — tap Emergency STOP." }
        if !isArmed { return "Enable Arm voice to unlock PTT." }
        return nil
    }

    init(client: any RadioClientProtocol = RSBA1ClientActor(), defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
        self.savedConnection = connectionStore.load() ?? SavedConnection()

        if let rawSource = defaults.string(forKey: Self.powerSourceKey),
           let source = IC705PowerSource(rawValue: rawSource) {
            self.ic705PowerSource = source
        } else {
            self.ic705PowerSource = .external
        }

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
        Task { [client] in
            try? await client.setModulationManagement(.data, enabled: initialManageData)
            try? await client.setModulationManagement(.voice, enabled: initialManageVoice)
        }
    }

    func connect(using connection: SavedConnection? = nil) async {
        let target = connection ?? savedConnection
        if let connection {
            savedConnection = connection
            try? connectionStore.save(connection)
        }
        activeErrorBanner = nil
        activeSessionID = UUID()

        let config = RadioConnectionConfig(
            host: target.host.trimmingCharacters(in: .whitespacesAndNewlines),
            profile: target.profile,
            username: target.username,
            password: target.password
        )
        await audio.start(foregroundActive: sceneActive)
        do {
            try await client.connect(config: config)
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
    }

    func saveCredentials(_ connection: SavedConnection) throws {
        savedConnection = connection
        try connectionStore.save(connection)
    }

    func clearSavedCredentials() throws {
        savedConnection = SavedConnection(profile: savedConnection.profile)
        try connectionStore.clear()
    }

    func setFrequencyHz(_ hz: UInt64) async {
        do { try await client.setFrequencyHz(hz) }
        catch { reportActionError(error) }
    }

    func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async {
        do { try await client.setOperatingMode(mode, dataMode: dataMode, filter: filter) }
        catch { reportActionError(error) }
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

    func toggleNoiseBlanker() async {
        do { try await client.setNoiseBlanker(!state.noiseBlankerEnabled) }
        catch { reportActionError(error) }
    }

    func toggleNoiseReduction() async {
        do { try await client.setNoiseReduction(!state.noiseReductionEnabled) }
        catch { reportActionError(error) }
    }

    func setRFPowerPercent(_ percent: Int) async {
        do { try await client.setRFPowerPercent(percent) }
        catch { reportActionError(error) }
    }

    func setModulationManagement(_ path: ModulationPath, enabled: Bool) async {
        let key = (path == .data) ? Self.manageDataModKey : Self.manageVoiceModKey
        defaults.set(enabled, forKey: key)
        do { try await client.setModulationManagement(path, enabled: enabled) }
        catch { reportActionError(error) }
    }

    func setArmed(_ armed: Bool) async {
        if armed {
            guard canArmVoice else {
                let reason = pttAvailabilityHint ?? "Audio not ready for transmit."
                appendLog(reason, isError: true)
                return
            }
            do { try await client.setPTTArmed(true) }
            catch { reportActionError(error) }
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
        let nowActive = (phase == .active)
        sceneActive = nowActive
        if !nowActive {
            await disarmAndStopTx(reason: "App inactive")
            if phase == .background,
               state.phase.hasOpenSession,
               !audio.isRunning || !audio.isPlaybackOnly {
                await audio.start(foregroundActive: false)
            }
        } else {
            endBackgroundTask()
            if state.phase.hasOpenSession,
               !audio.isRunning || (audio.isPlaybackOnly && !audio.isAirPlayOutput) {
                await audio.start(foregroundActive: true)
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
                try? await self.client.sendTxPCM48kMono16(data)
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
            if !newState.isTransmitting {
                audio.stopCapture()
                activeCaptureGeneration = nil
                stopTxCountdown()
            }
            if !newState.phase.hasOpenSession && wasOpen {
                liveActivity.end()
            } else {
                syncLiveActivity()
            }
        case .log(let message):
            appendLog(message, isError: false)
        case .error(let err):
            let message = err.localizedDescription
            appendLog(message, isError: true)
            activeErrorBanner = message
        case .pttAutoStopped(let reason):
            audio.stopCapture()
            activeCaptureGeneration = nil
            stopTxCountdown()
            appendLog("PTT stopped: \(reason)", isError: false)
        }
    }

    private func handleAudioEvent(_ event: AudioSessionEvent) async {
        switch event {
        case .activated:
            syncLiveActivity()
        case .interrupted(let reason):
            appendLog("Audio interrupted: \(reason)", isError: true)
            await disarmAndStopTx(reason: "Audio interrupted")
            if !sceneActive && state.phase.hasOpenSession {
                beginBackgroundDisconnect()
            }
        case .resumptionRecommended(let shouldResume):
            if shouldResume && state.phase.hasOpenSession {
                endBackgroundTask()
                await audio.start(foregroundActive: sceneActive)
            }
        case .routeChanged(let reason, let routeDescription, _, _):
            appendLog("Audio route changed: \(routeDescription) (\(reason))", isError: false)
            await disarmAndStopTx(reason: "Audio route changed")
            if state.phase.hasOpenSession {
                await audio.start(foregroundActive: sceneActive)
            }
        case .configurationChanged, .mediaServicesReset:
            await disarmAndStopTx(reason: "Audio engine reset")
            if state.phase.hasOpenSession {
                await audio.start(foregroundActive: sceneActive)
            }
        case .error(let message):
            appendLog(message, isError: true)
            await disarmAndStopTx(reason: "Audio error")
        }
    }

    private func beginBackgroundDisconnect() {
        guard backgroundTaskID == .invalid else { return }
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
            radioName: state.connectedRadioName.isEmpty ? savedConnection.profile.name : state.connectedRadioName,
            state: state,
            isRecording: recording.isRecording,
            recordingStartDate: recording.recordingStartDate,
            canRecord: state.phase.hasOpenSession
        )
    }

    private func startTxCountdown() {
        txCountdownTask?.cancel()
        txRemainingSeconds = Self.maxTxSeconds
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
        txRemainingSeconds = Self.maxTxSeconds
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
