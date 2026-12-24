// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct RSBA1TimingConfig: Sendable {
    public var loginTimeout: Duration
    public var streamGrantTimeout: Duration
    public var tokenRenewalInterval: Duration
    public var civWatchdogInterval: Duration
    public var audioWatchdogInterval: Duration
    public var statusPollInterval: Duration
    public var txMeterPollInterval: Duration
    public var maxTransmitDuration: Duration
    public var civRetryInterval: Duration
    public var toneTuneDuration: Duration
    public var autoTuneTimeout: Duration
    /// Silence on every stream (pings included) after which the link is declared dead.
    public var linkLossTimeout: Duration
    /// Shorter limit while the radio may be transmitting: it stays keyed until the app reconnects.
    public var transmitLinkLossTimeout: Duration
    public var streamConfigProvider: @Sendable (UDPStreamKind) -> UDPStreamConfig

    public init(
        loginTimeout: Duration = .seconds(5),
        streamGrantTimeout: Duration = .seconds(5),
        tokenRenewalInterval: Duration = .seconds(60),
        civWatchdogInterval: Duration = .seconds(5),
        audioWatchdogInterval: Duration = .seconds(30),
        statusPollInterval: Duration = .seconds(1),
        txMeterPollInterval: Duration = .milliseconds(250),
        maxTransmitDuration: Duration = .seconds(180),
        civRetryInterval: Duration = .milliseconds(500),
        toneTuneDuration: Duration = .seconds(5),
        autoTuneTimeout: Duration = .seconds(30),
        linkLossTimeout: Duration = .seconds(15),
        transmitLinkLossTimeout: Duration = .seconds(5),
        streamConfigProvider: @escaping @Sendable (UDPStreamKind) -> UDPStreamConfig = { UDPStreamConfig.standard(for: $0) }
    ) {
        self.loginTimeout = loginTimeout
        self.streamGrantTimeout = streamGrantTimeout
        self.tokenRenewalInterval = tokenRenewalInterval
        self.civWatchdogInterval = civWatchdogInterval
        self.audioWatchdogInterval = audioWatchdogInterval
        self.statusPollInterval = statusPollInterval
        self.txMeterPollInterval = txMeterPollInterval
        self.maxTransmitDuration = maxTransmitDuration
        self.civRetryInterval = civRetryInterval
        self.toneTuneDuration = toneTuneDuration
        self.autoTuneTimeout = autoTuneTimeout
        self.linkLossTimeout = linkLossTimeout
        self.transmitLinkLossTimeout = transmitLinkLossTimeout
        self.streamConfigProvider = streamConfigProvider
    }

    public static let standard = RSBA1TimingConfig()
}

/// Deterministic RS-BA1 session engine coordinating UDP streams, CI-V transactions,
/// durable modulation/tune journaling, PTT unlock gating, and TX/RX audio framing.
public actor RSBA1ClientActor: RadioClientProtocol {
    public nonisolated let events: AsyncStream<RadioClientEvent>
    public nonisolated let rxAudioFrames: AsyncStream<Data>
    public nonisolated var maxTransmitDuration: Duration { timing.maxTransmitDuration }

    private let socketFactory: UDPDatagramSocketFactory
    private let restoreStore: RestoreStore
    private let timing: RSBA1TimingConfig
    private let eventContinuation: AsyncStream<RadioClientEvent>.Continuation
    private let rxAudioContinuation: AsyncStream<Data>.Continuation

    private var state = RadioState()
    func currentState() -> RadioState { state }
    private var activeConfig: RadioConnectionConfig?
    private var encodedUsername = Data()
    private var managesDataModPref = true
    private var managesVoiceModPref = true
    private var dataModRestoreTargetPref: UInt8?
    private var voiceModRestoreTargetPref: UInt8?

    private var controlStream: UDPStreamActor?
    private var civStream: UDPStreamActor?
    private var audioStream: UDPStreamActor?
    private var civEngine: CIVCommandEngine?
    private var civDefragmenter = CIVStreamDefragmenter(radioAddress: 0xB6)

    private var controlInnerSeq: UInt16 = 0x0030
    private var civSendSeq: UInt16 = 0
    private var txAudioSeq: UInt16 = 0
    private var tokRequest: UInt16 = 0
    private var token: UInt32 = 0

    private var ownsVoicePTT = false
    /// True from the moment key-down is sent until it is confirmed or undone. The radio may be keyed.
    private var pttStartInFlight = false
    private var pttReleaseRequested = false
    private var ownsToneTune = false
    private var tuneCancelled = false
    private var isDisconnecting = false
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped by every connect and disconnect so a superseded connect never tears down its successor.
    private var sessionGeneration: UInt64 = 0
    private var idlePollCounter: UInt64 = 0
    private var civStallCount: Int = 0
    private var audioStallAlerted = false
    private var txPCMBuffer = Data()

    private var lastCIVReceivedAt: ContinuousClock.Instant = .now
    private var lastAudioReceivedAt: ContinuousClock.Instant = .now

    private var controlEventTask: Task<Void, Never>?
    private var civEventTask: Task<Void, Never>?
    private var audioEventTask: Task<Void, Never>?
    private var tokenRenewalTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pttTimeoutTask: Task<Void, Never>?
    private var linkMonitorTask: Task<Void, Never>?
    private var tuneSleepTask: Task<Void, Never>?

    // MARK: - Handshake Synchronization (Zero Polling)

    private enum HandshakeStage: Equatable {
        case idle
        case awaitingLogin(expectedTokRequest: UInt16)
        case awaitingAuthAndCaps(RadioConnectionConfig)
        case awaitingStreamGrant(RadioConnectionConfig)
        case ready
    }

    private enum StreamGrant {
        case ports(civ: UInt16, audio: UInt16)
    }

    private struct HandshakeWaiter {
        let id: UUID
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<Void, Error>
    }

    private var handshakeStage: HandshakeStage = .idle
    private var loginReply: RSBA1Packet.LoginResponse?
    private var authOK = false
    private var discoveredRadio: RSBA1Packet.DiscoveredRadio?
    private var streamGrant: StreamGrant?
    private var pendingHandshakeError: RadioClientError?
    private var handshakeWaiter: HandshakeWaiter?

    public init(
        socketFactory: @escaping UDPDatagramSocketFactory = { NWDatagramSocket() },
        restoreStore: RestoreStore = RestoreStore(),
        timing: RSBA1TimingConfig = .standard
    ) {
        self.socketFactory = socketFactory
        self.restoreStore = restoreStore
        self.timing = timing
        let ev = AsyncStream<RadioClientEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let rx = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.events = ev.stream
        self.eventContinuation = ev.continuation
        self.rxAudioFrames = rx.stream
        self.rxAudioContinuation = rx.continuation
    }

    // MARK: - Connection Lifecycle

    public func connect(config: RadioConnectionConfig) async throws {
        try await establishSession(config: config, sendWakePowerOn: false)
    }

    public func wakeAndConnect(config: RadioConnectionConfig) async throws {
        try await establishSession(config: config, sendWakePowerOn: true)
    }

    private func establishSession(config: RadioConnectionConfig, sendWakePowerOn: Bool) async throws {
        while state.phase != .disconnected || controlStream != nil || isDisconnecting {
            await disconnect()
        }
        // No suspension point may separate this from assigning the streams below.
        sessionGeneration &+= 1
        let generation = sessionGeneration

        do {
            state = RadioState()
            state.managesDataMod = managesDataModPref
            state.managesVoiceMod = managesVoiceModPref
            state.phase = .connecting
            state.civAddress = config.profile.defaultCIVAddress
            state.statusMessage = sendWakePowerOn ? "Waking \(config.host)..." : "Connecting to \(config.host)..."
            publishState()

            let encodedUser = try Passcode.encode(config.username)
            let encodedPass = try Passcode.encode(config.password)
            self.activeConfig = config
            self.encodedUsername = encodedUser

            let control = UDPStreamActor(config: timing.streamConfigProvider(.control), socket: socketFactory())
            let civ = UDPStreamActor(config: timing.streamConfigProvider(.civ), socket: socketFactory())
            let audio = UDPStreamActor(config: timing.streamConfigProvider(.audio), socket: socketFactory())
            self.controlStream = control
            self.civStream = civ
            self.audioStream = audio

            let civLocalPort = try await civ.bindLocal(port: 0)
            let audioLocalPort = try await audio.bindLocal(port: 0)

            try await control.start(host: config.host, remotePort: config.controlPort)
            try requireCurrentSession(generation)
            startControlConsumer(control)

            resetHandshakeProgress()
            controlInnerSeq = 0x0030
            civSendSeq = 0
            txAudioSeq = 0
            tokRequest = UInt16.random(in: 1...UInt16.max)
            token = 0

            let controlLocalSID = await control.localSID
            let controlRemoteSID = await control.remoteSID

            // 1. Login
            handshakeStage = .awaitingLogin(expectedTokRequest: tokRequest)
            let loginPkt = RSBA1Packet.login(
                senderID: controlLocalSID,
                receiverID: controlRemoteSID,
                innerSeq: nextControlInnerSeq(),
                tokRequest: tokRequest,
                encodedUsername: encodedUser,
                encodedPassword: encodedPass,
                clientName: config.clientName
            )
            try await control.sendTracked(loginPkt)
            try await waitForHandshake(timeout: timing.loginTimeout, timeoutMessage: "Timed out waiting for login response") {
                loginReply != nil
            }
            try requireCurrentSession(generation)
            guard let login = loginReply else {
                throw RadioClientError.handshakeTimeout("Missing login response")
            }
            token = login.token

            // 2. Token Ack (0x02) + Token Auth (0x05) & Capabilities (order-independent)
            handshakeStage = .awaitingAuthAndCaps(config)
            let tokenAck = RSBA1Packet.tokenRequest(
                senderID: controlLocalSID,
                receiverID: controlRemoteSID,
                magic: RSBA1Constants.tokenAckMagic,
                innerSeq: nextControlInnerSeq(),
                tokRequest: tokRequest,
                token: token
            )
            let tokenAuth = RSBA1Packet.tokenRequest(
                senderID: controlLocalSID,
                receiverID: controlRemoteSID,
                magic: RSBA1Constants.tokenRenewMagic,
                innerSeq: nextControlInnerSeq(),
                tokRequest: tokRequest,
                token: token
            )
            try await control.sendTracked(tokenAck)
            try await control.sendTracked(tokenAuth)
            try await waitForHandshake(timeout: timing.streamGrantTimeout, timeoutMessage: "Timed out waiting for authorization and capabilities") {
                authOK && discoveredRadio != nil
            }
            try requireCurrentSession(generation)
            guard let radio = discoveredRadio else {
                throw RadioClientError.handshakeTimeout("Missing radio capabilities")
            }

            // 3. Stream Request & Grant (0x50 StreamStatus or 0x90 ConnInfoNotice)
            handshakeStage = .awaitingStreamGrant(config)
            let currentLocalSID = await control.localSID
            let currentRemoteSID = await control.remoteSID
            let streamReq = RSBA1Packet.streamRequest(
                senderID: currentLocalSID,
                receiverID: currentRemoteSID,
                innerSeq: nextControlInnerSeq(),
                tokRequest: tokRequest,
                token: token,
                radio: radio,
                encodedUsername: encodedUser,
                civLocalPort: civLocalPort,
                audioLocalPort: audioLocalPort
            )
            try await control.sendTracked(streamReq)
            try await waitForHandshake(timeout: timing.streamGrantTimeout, timeoutMessage: "Timed out waiting for stream grant") {
                streamGrant != nil
            }
            try requireCurrentSession(generation)
            guard case .ports(let grantedCIVPort, let grantedAudioPort) = streamGrant else {
                throw RadioClientError.handshakeTimeout("Missing stream grant")
            }
            handshakeStage = .ready

            // 4. Start CI-V & Audio Streams
            let radioAddress = radio.civAddress != 0 ? radio.civAddress : config.profile.defaultCIVAddress
            state.civAddress = radioAddress
            civDefragmenter = CIVStreamDefragmenter(radioAddress: radioAddress)
            let minPace: Duration = timing.civRetryInterval < .milliseconds(100) ? .milliseconds(2) : .milliseconds(20)
            civEngine = CIVCommandEngine(retryInterval: timing.civRetryInterval, maxAttempts: 3, minimumPace: minPace)

            try await civ.start(host: config.host, remotePort: grantedCIVPort)
            try await audio.start(host: config.host, remotePort: grantedAudioPort)
            try requireCurrentSession(generation)
            let now = ContinuousClock.now
            lastCIVReceivedAt = now
            lastAudioReceivedAt = now
            startCIVConsumer(civ)
            startAudioConsumer(audio)

            let civOpen = RSBA1Packet.civOpenClose(
                senderID: await civ.localSID,
                receiverID: await civ.remoteSID,
                sendSeq: nextCIVSeq(),
                isClose: false,
                openMagic: 0x04
            )
            try await civ.sendTracked(civOpen)

            if sendWakePowerOn {
                _ = try? await executeCIV([0x18, 0x01]) { $0.isAck }
                await waitForRadioBootAfterWake()
            }

            // 5. Initial Transceiver State, Unkey Safety, Crash Recovery & Modulation Setup
            try await queryInitialState(config: config)
            try requireCurrentSession(generation)
            if state.isTransmitting {
                _ = try await executeCIV([0x1C, 0x00, 0x00]) { frame in
                    frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00, expectedValue: 0x00)
                }
                _ = try await executeCIV([0x1C, 0x00]) { frame in
                    Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00)
                }
                state.isTransmitting = false
            }

            try await restorePendingTuneIfNeeded(config: config)
            try await configureModulationPathsOnConnect(config: config)
            try requireCurrentSession(generation)

            state.isPTTArmed = false
            state.phase = .ready
            state.connectedRadioName = radio.name
            state.statusMessage = "Connected to \(radio.name)"
            publishState()

            startSessionLoops()
        } catch {
            // A disconnect or newer connect already tore this attempt down.
            guard generation == sessionGeneration else { throw RadioClientError.cancelled }
            await cleanupAfterConnectFailure(error)
            throw error
        }
    }

    private func requireCurrentSession(_ generation: UInt64) throws {
        guard generation == sessionGeneration else { throw RadioClientError.cancelled }
    }

    public func powerOffAndDisconnect() async throws {
        _ = try requireReadyForControl()
        if ownsVoicePTT || pttStartInFlight || state.transmitUncertain {
            await stopPTT(reason: "Powering off", forceRadioUnkey: true)
        }
        if ownsToneTune || state.isTuning {
            await cancelTune()
        }
        if let config = activeConfig {
            try? await restorePendingTuneIfNeeded(config: config)
            await restoreModulationPathsOnDisconnect(config: config)
        }
        _ = try? await executeCIV([0x18, 0x00]) { $0.isAck }
        await disconnect()
    }

    public func disconnect() async {
        await tearDownSession(linkIsDead: false)
    }

    /// Reports an unrequested disconnect, tears the session down, then emits `.linkLost`.
    private func handleLinkLoss(_ message: String) async {
        guard state.phase.hasOpenSession, !isDisconnecting else { return }
        eventContinuation.yield(.error(.disconnected(message)))
        await tearDownSession(linkIsDead: true)
        eventContinuation.yield(.linkLost(message))
    }

    /// With `linkIsDead`, skips every CI-V exchange that would only time out. Journaled
    /// settings stay on disk and are restored by the next connect.
    private func tearDownSession(linkIsDead: Bool) async {
        if isDisconnecting {
            await withCheckedContinuation { disconnectWaiters.append($0) }
            return
        }
        isDisconnecting = true
        sessionGeneration &+= 1
        defer {
            isDisconnecting = false
            let waiters = disconnectWaiters
            disconnectWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        cancelSessionTasks()
        tuneCancelled = true
        tuneSleepTask?.cancel()
        tuneSleepTask = nil
        failHandshakeWaiter(with: RadioClientError.cancelled)

        let hadOpenSession = state.phase.hasOpenSession
        if hadOpenSession {
            state.phase = .disconnecting
            state.statusMessage = "Disconnecting..."
            publishState()

            if linkIsDead {
                if mayBeKeyed, let civ = civStream {
                    let unkey = CIVCodec.encode(command: [0x1C, 0x00, 0x00], radioAddress: state.civAddress)
                    try? await sendEncodedCIV(unkey, on: civ)
                }
                ownsVoicePTT = false
                ownsToneTune = false
            } else if ownsVoicePTT || pttStartInFlight || state.transmitUncertain {
                await stopPTT(reason: "Disconnected", forceRadioUnkey: true)
            }
            if ownsToneTune {
                ownsToneTune = false
                _ = try? await executeCIV([0x1C, 0x00, 0x00]) { frame in
                    frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00, expectedValue: 0x00)
                }
            }
            if !linkIsDead, let config = activeConfig {
                try? await restorePendingTuneIfNeeded(config: config)
                await restoreModulationPathsOnDisconnect(config: config)
            }
            if let civ = civStream {
                let closePkt = RSBA1Packet.civOpenClose(
                    senderID: await civ.localSID,
                    receiverID: await civ.remoteSID,
                    sendSeq: nextCIVSeq(),
                    isClose: true
                )
                try? await civ.sendTracked(closePkt)
            }
        }

        await civEngine?.cancelAll()
        civEngine = nil

        audioEventTask?.cancel()
        audioEventTask = nil
        civEventTask?.cancel()
        civEventTask = nil
        controlEventTask?.cancel()
        controlEventTask = nil

        if let audio = audioStream {
            await audio.stop(sendDisconnect: true)
            audioStream = nil
        }
        if let civ = civStream {
            await civ.stop(sendDisconnect: true)
            civStream = nil
        }
        if let control = controlStream {
            if token != 0 {
                let removeToken = RSBA1Packet.tokenRequest(
                    senderID: await control.localSID,
                    receiverID: await control.remoteSID,
                    magic: RSBA1Constants.tokenRemoveMagic,
                    innerSeq: nextControlInnerSeq(),
                    tokRequest: tokRequest,
                    token: token
                )
                try? await control.sendTracked(removeToken)
            }
            await control.stop(sendDisconnect: true)
            controlStream = nil
        }

        activeConfig = nil
        encodedUsername = Data()
        txPCMBuffer.removeAll()
        ownsVoicePTT = false
        ownsToneTune = false
        token = 0
        handshakeStage = .idle
        state = RadioState()
        state.managesDataMod = managesDataModPref
        state.managesVoiceMod = managesVoiceModPref
        publishState()
    }

    /// Whether this client may have left the radio transmitting.
    private var mayBeKeyed: Bool {
        ownsVoicePTT || pttStartInFlight || ownsToneTune || state.transmitUncertain
    }

    public func disconnectForTermination() async {
        sessionGeneration &+= 1
        cancelSessionTasks()
        tuneCancelled = true
        tuneSleepTask?.cancel()
        tuneSleepTask = nil
        failHandshakeWaiter(with: RadioClientError.cancelled)

        await civEngine?.cancelAll()
        civEngine = nil

        audioEventTask?.cancel()
        audioEventTask = nil
        civEventTask?.cancel()
        civEventTask = nil
        controlEventTask?.cancel()
        controlEventTask = nil

        if let civ = civStream {
            if mayBeKeyed {
                let unkeyCIV = CIVCodec.encode(command: [0x1C, 0x00, 0x00], radioAddress: state.civAddress)
                try? await sendEncodedCIV(unkeyCIV, on: civ)
            }
            let closePkt = RSBA1Packet.civOpenClose(
                senderID: await civ.localSID,
                receiverID: await civ.remoteSID,
                sendSeq: nextCIVSeq(),
                isClose: true
            )
            try? await civ.sendTracked(closePkt)
        }

        if let audio = audioStream {
            await audio.stop(sendDisconnect: true)
            audioStream = nil
        }
        if let civ = civStream {
            await civ.stop(sendDisconnect: true)
            civStream = nil
        }
        if let control = controlStream {
            if token != 0 {
                let removeToken = RSBA1Packet.tokenRequest(
                    senderID: await control.localSID,
                    receiverID: await control.remoteSID,
                    magic: RSBA1Constants.tokenRemoveMagic,
                    innerSeq: nextControlInnerSeq(),
                    tokRequest: tokRequest,
                    token: token
                )
                try? await control.sendTracked(removeToken)
            }
            await control.stop(sendDisconnect: true)
            controlStream = nil
        }

        activeConfig = nil
        encodedUsername = Data()
        txPCMBuffer.removeAll()
        ownsVoicePTT = false
        ownsToneTune = false
        token = 0
        handshakeStage = .idle
        state = RadioState()
        state.managesDataMod = managesDataModPref
        state.managesVoiceMod = managesVoiceModPref
        publishState()
    }

    // MARK: - Transceiver Controls

    public func setFrequencyHz(_ hz: UInt64) async throws {
        let config = try requireReadyForControl()
        guard config.profile.canReceive(hz) else {
            throw RadioClientError.invalidInput(
                "\(FrequencyInput.megahertz(hz)) MHz is outside what the \(config.profile.name) receives (\(config.profile.receiveRangeText))"
            )
        }
        let payload = [UInt8(0x05)] + CIVCodec.encodeFrequencyHz(hz)
        _ = try await executeCIV(payload) { frame in
            frame.isAck || frame.command == 0x00 || frame.command == 0x03
        }
        state.frequencyHz = hz
        publishState()
    }

    public func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async throws {
        let config = try requireReadyForControl()
        guard config.profile.supportedModes.contains(mode) else {
            throw RadioClientError.invalidInput("\(config.profile.name) does not support \(mode.rawValue.uppercased()) mode")
        }
        guard (1...3).contains(filter) else {
            throw RadioClientError.invalidInput("IF filter must be 1, 2, or 3")
        }
        _ = try await executeCIV([0x06, mode.civCode, UInt8(filter)]) { frame in
            frame.isAck || frame.command == 0x01 || frame.command == 0x04
        }
        let effectiveDataMode = mode.supportsDataMode ? dataMode : false
        if mode.supportsDataMode {
            let dataCmd: [UInt8] = effectiveDataMode ? [0x1A, 0x06, 0x01, UInt8(filter)] : [0x1A, 0x06, 0x00, 0x00]
            _ = try await executeCIV(dataCmd) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1A, sub: 0x06)
            }
        }
        state.mode = mode
        state.unsupportedModeCode = nil
        state.dataMode = effectiveDataMode
        state.filter = filter
        state.filterWidthIndex = nil
        disarmIfVoicePathInvalid()
        publishState()
        await requestFilterWidth()
    }

    /// Asks for the IF width; the reply arrives through `handleInboundCIVFrame`.
    private func requestFilterWidth() async {
        guard RadioMode.hasAdjustableWidth(civCode: state.modeCIVCode) else { return }
        try? await sendCIVFireAndForget([0x1A, 0x03])
    }

    public func setPreamp(_ mode: PreampMode) async throws {
        let config = try requireReadyForControl()
        if mode == .preamp2 && !config.profile.supportsPreamp2(atFrequencyHz: state.frequencyHz) {
            throw RadioClientError.invalidInput("\(config.profile.name) does not support P.AMP 2 on this band")
        }
        _ = try await executeCIV([0x16, 0x02, mode.rawValue]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x16, sub: 0x02)
        }
        state.preamp = mode
        publishState()
    }

    public func setNoiseBlanker(_ enabled: Bool) async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x16, 0x22, enabled ? 0x01 : 0x00]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x16, sub: 0x22)
        }
        state.noiseBlankerEnabled = enabled
        publishState()
    }

    public func setNoiseReduction(_ enabled: Bool) async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x16, 0x40, enabled ? 0x01 : 0x00]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x16, sub: 0x40)
        }
        state.noiseReductionEnabled = enabled
        publishState()
    }

    public func setAttenuator(_ enabled: Bool) async throws {
        let config = try requireReadyForControl()
        guard config.profile.supportsAttenuator else {
            throw RadioClientError.invalidInput("\(config.profile.name) does not have a hardware attenuator")
        }
        _ = try await executeCIV([0x11, enabled ? 0x20 : 0x00]) { frame in
            frame.isAck || frame.command == 0x11
        }
        state.attenuatorEnabled = enabled
        publishState()
    }

    public func setNoiseBlankerLevelPercent(_ percent: Int) async throws {
        _ = try requireReadyForControl()
        guard (0...100).contains(percent) else {
            throw RadioClientError.invalidInput("NB level must be 0...100%")
        }
        let raw = UInt8((Double(percent) / 100.0 * 255.0).rounded())
        let payload = [UInt8(0x14), 0x12] + CIVCodec.encodeLevel0To255(raw)
        _ = try await executeCIV(payload) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x12)
        }
        state.noiseBlankerLevelRaw = raw
        state.noiseBlankerLevelPercent = percent
        publishState()
    }

    public func setNoiseReductionLevelPercent(_ percent: Int) async throws {
        _ = try requireReadyForControl()
        guard (0...100).contains(percent) else {
            throw RadioClientError.invalidInput("NR level must be 0...100%")
        }
        let raw = UInt8((Double(percent) / 100.0 * 255.0).rounded())
        let payload = [UInt8(0x14), 0x06] + CIVCodec.encodeLevel0To255(raw)
        _ = try await executeCIV(payload) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x06)
        }
        state.noiseReductionLevelRaw = raw
        state.noiseReductionLevelPercent = percent
        publishState()
    }

    public func setAutoNotch(_ enabled: Bool) async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x16, 0x41, enabled ? 0x01 : 0x00]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x16, sub: 0x41)
        }
        state.autoNotchEnabled = enabled
        publishState()
    }

    public func setCompressor(_ enabled: Bool) async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x16, 0x44, enabled ? 0x01 : 0x00]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x16, sub: 0x44)
        }
        state.compressorEnabled = enabled
        publishState()
    }

    public func setRFGainPercent(_ percent: Int) async throws {
        _ = try requireReadyForControl()
        guard (0...100).contains(percent) else {
            throw RadioClientError.invalidInput("RF gain must be 0...100%")
        }
        let raw = UInt8((Double(percent) / 100.0 * 255.0).rounded())
        let payload = [UInt8(0x14), 0x02] + CIVCodec.encodeLevel0To255(raw)
        _ = try await executeCIV(payload) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x02)
        }
        state.rfGainRaw = raw
        state.rfGainPercent = percent
        publishState()
    }

    public func selectVFO(_ slot: VFOSlot) async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x07, slot.rawValue]) { frame in
            frame.isAck || frame.command == 0x07
        }
        state.activeVFO = slot
        _ = try? await executeCIV([0x03]) { $0.command == 0x03 || $0.command == 0x00 }
        _ = try? await executeCIV([0x04]) { $0.command == 0x04 || $0.command == 0x01 }
        _ = try? await executeCIV([0x1A, 0x06]) { Self.isSubcommandReply($0, command: 0x1A, sub: 0x06) }
        disarmIfVoicePathInvalid()
        publishState()
        await requestFilterWidth()
    }

    public func equalizeVFOs() async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x07, 0xA0]) { frame in
            frame.isAck || frame.command == 0x07
        }
    }

    public func swapVFOs() async throws {
        _ = try requireReadyForControl()
        _ = try await executeCIV([0x07, 0xB0]) { frame in
            frame.isAck || frame.command == 0x07
        }
        _ = try? await executeCIV([0x03]) { $0.command == 0x03 || $0.command == 0x00 }
        _ = try? await executeCIV([0x04]) { $0.command == 0x04 || $0.command == 0x01 }
        _ = try? await executeCIV([0x1A, 0x06]) { Self.isSubcommandReply($0, command: 0x1A, sub: 0x06) }
        disarmIfVoicePathInvalid()
        publishState()
        await requestFilterWidth()
    }

    public func setSplitDuplex(_ mode: SplitDuplexMode) async throws {
        _ = try requireReadyForControl()
        let wireCode: UInt8
        switch mode {
        case .off:
            wireCode = (state.splitDuplexMode == .dupMinus || state.splitDuplexMode == .dupPlus) ? 0x10 : 0x00
        case .split, .dupMinus, .dupPlus:
            wireCode = mode.rawValue
        }
        _ = try await executeCIV([0x0F, wireCode]) { frame in
            frame.isAck || frame.command == 0x0F
        }
        state.splitDuplexMode = mode
        publishState()
    }

    public func setRepeaterToneMode(_ mode: RepeaterToneMode) async throws {
        _ = try requireReadyForControl()
        switch mode {
        case .off:
            _ = try await executeCIV([0x16, 0x42, 0x00]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x42) }
            _ = try await executeCIV([0x16, 0x43, 0x00]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x43) }
        case .tone:
            _ = try await executeCIV([0x16, 0x43, 0x00]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x43) }
            _ = try await executeCIV([0x16, 0x42, 0x01]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x42) }
        case .tsql:
            _ = try await executeCIV([0x16, 0x42, 0x00]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x42) }
            _ = try await executeCIV([0x16, 0x43, 0x01]) { $0.isAck || Self.isSubcommandReply($0, command: 0x16, sub: 0x43) }
        }
        state.repeaterToneMode = mode
        publishState()
    }

    public func setRepeaterToneTenthsHz(_ tenthsHz: UInt16) async throws {
        _ = try requireReadyForControl()
        guard CTCSSTone.standardTenthsHz.contains(tenthsHz) else {
            throw RadioClientError.invalidInput("Unsupported CTCSS tone frequency")
        }
        let bcd = CIVCodec.encodeCTCSSTenths(tenthsHz)
        _ = try await executeCIV([0x1B, 0x00] + bcd) { $0.isAck || Self.isSubcommandReply($0, command: 0x1B, sub: 0x00) }
        _ = try await executeCIV([0x1B, 0x01] + bcd) { $0.isAck || Self.isSubcommandReply($0, command: 0x1B, sub: 0x01) }
        state.repeaterToneTenthsHz = tenthsHz
        publishState()
    }

    public func setRFPowerPercent(_ percent: Int) async throws {
        _ = try requireReadyForControl()
        guard (0...100).contains(percent) else {
            throw RadioClientError.invalidInput("RF power must be 0...100%")
        }
        let raw = UInt8((Double(percent) / 100.0 * 255.0).rounded())
        let payload = [UInt8(0x14), 0x0A] + CIVCodec.encodeLevel0To255(raw)
        _ = try await executeCIV(payload) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x0A)
        }
        state.rfPowerRaw = raw
        state.rfPowerPercent = percent
        publishState()
    }

    public func setModulationManagement(_ path: ModulationPath, enabled: Bool) async throws {
        switch path {
        case .data:
            managesDataModPref = enabled
            state.managesDataMod = enabled
        case .voice:
            managesVoiceModPref = enabled
            state.managesVoiceMod = enabled
        }
        guard activeConfig != nil, state.phase.hasOpenSession else {
            publishState()
            return
        }
        let config = try requireReadyForControl()
        try await syncModulationPath(path, enabled: enabled, config: config)
        refreshModRestorePending(config: config)
        disarmIfVoicePathInvalid()
        publishState()
    }

    public func setModulationRestoreTarget(_ path: ModulationPath, source: UInt8?) async {
        let sanitized: UInt8? = (source == 0) ? nil : source
        switch path {
        case .data: dataModRestoreTargetPref = sanitized
        case .voice: voiceModRestoreTargetPref = sanitized
        }
        guard let config = activeConfig, state.phase.hasOpenSession else { return }
        let enabled = (path == .data) ? state.managesDataMod : state.managesVoiceMod
        if enabled {
            let target = Self.safeRestoreModValue(sanitized, profile: config.profile)
            try? restoreStore.record(target, for: Self.modJournalKey(path, config: config))
            refreshModRestorePending(config: config)
            publishState()
        }
    }

    // MARK: - PTT Unlock Gate & TX Audio

    public func setPTTArmed(_ armed: Bool) async throws {
        if !armed {
            state.isPTTArmed = false
            if ownsVoicePTT || pttStartInFlight {
                await stopPTT(reason: "Voice PTT disarmed", forceRadioUnkey: false)
            } else {
                publishState()
            }
            return
        }

        let config = try requireVoiceTransmitPrerequisites()
        try verifyActiveVoicePath(config: config)
        state.isPTTArmed = true
        publishState()
    }

    public func startPTT() async throws {
        guard state.isPTTArmed else {
            throw RadioClientError.transmitLocked("Voice PTT is locked. Enable Arm Voice first.")
        }
        let config = try requireVoiceTransmitPrerequisites()
        try verifyActiveVoicePath(config: config)
        guard !pttStartInFlight else { throw RadioClientError.cancelled }

        pttStartInFlight = true
        pttReleaseRequested = false
        defer { pttStartInFlight = false }

        do {
            _ = try await executeCIV([0x1C, 0x00, 0x01]) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00, expectedValue: 0x01)
            }
        } catch {
            // Only the reply may have been lost: the radio could be transmitting.
            if state.phase.hasOpenSession {
                await unkeyRadio(reason: "Key-down failed")
            }
            throw error
        }

        // Released, disarmed or disconnected while awaiting the CI-V reply.
        guard state.phase == .ready, state.isPTTArmed, !pttReleaseRequested else {
            if state.phase.hasOpenSession {
                await unkeyRadio(reason: "Released")
            }
            throw RadioClientError.cancelled
        }

        ownsVoicePTT = true
        state.isTransmitting = true
        state.hasTxMeters = false
        state.phase = .transmitting
        txPCMBuffer.removeAll(keepingCapacity: true)
        publishState()

        pttTimeoutTask?.cancel()
        let maxDuration = timing.maxTransmitDuration
        pttTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: maxDuration)
            } catch {
                return
            }
            await self?.handleMaxTransmitReached()
        }
    }

    public func stopPTT(reason: String, forceRadioUnkey: Bool) async {
        pttTimeoutTask?.cancel()
        pttTimeoutTask = nil
        txPCMBuffer.removeAll(keepingCapacity: true)

        if pttStartInFlight { pttReleaseRequested = true }
        // The CI-V bus is FIFO, so an unkey issued during key-down is sent right after it.
        let shouldUnkey = ownsVoicePTT || pttStartInFlight || state.transmitUncertain || forceRadioUnkey
        ownsVoicePTT = false
        if forceRadioUnkey {
            state.isPTTArmed = false
        }

        guard shouldUnkey, civEngine != nil else {
            publishState()
            return
        }
        await unkeyRadio(reason: reason)
    }

    /// Sends key-up and records whether the radio confirmed it.
    private func unkeyRadio(reason: String) async {
        do {
            _ = try await executeCIV([0x1C, 0x00, 0x00]) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00, expectedValue: 0x00)
            }
            state.isTransmitting = false
            state.transmitUncertain = false
            if state.phase == .transmitting {
                state.phase = .ready
            }
            state.statusMessage = reason
            publishState()
        } catch {
            state.transmitUncertain = true
            state.isPTTArmed = false
            if state.phase == .transmitting {
                state.phase = .ready
            }
            publishState()
            eventContinuation.yield(.error(.commandTimeout("Transmitter release unconfirmed")))
        }
    }

    public func sendTxPCM48kMono16(_ pcmData: Data) async throws {
        guard (ownsVoicePTT && state.isPTTArmed) || ownsToneTune else {
            throw RadioClientError.transmitLocked("Transmit is not active")
        }
        guard !pcmData.isEmpty && pcmData.count.isMultiple(of: 2) && pcmData.count <= 19_200 else {
            throw RadioClientError.invalidInput("Invalid TX PCM chunk size")
        }
        guard let audioStream else {
            throw RadioClientError.disconnected("Audio stream is not open")
        }

        txPCMBuffer.append(pcmData)
        let localSID = await audioStream.localSID
        let remoteSID = await audioStream.remoteSID

        while txPCMBuffer.count >= RSBA1Constants.txPCMFrameBytes {
            let chunk = Data(txPCMBuffer.prefix(RSBA1Constants.txPCMFrameBytes))
            txPCMBuffer.removeFirst(RSBA1Constants.txPCMFrameBytes)
            let split = try RSBA1Packet.splitTxPCMFrame1920(
                chunk,
                senderID: localSID,
                receiverID: remoteSID,
                startingAudioSeq: txAudioSeq
            )
            txAudioSeq = split.nextAudioSeq
            try await audioStream.sendTracked(split.part1)
            try await audioStream.sendTracked(split.part2)
        }
    }

    // MARK: - Antenna Tuning

    public func runTune(_ kind: TuneKind) async throws {
        let config = try requireReadyForControl()
        guard !state.isTransmitting, !state.transmitUncertain, !pttStartInFlight else {
            throw RadioClientError.transmitLocked("Cannot tune while transmitting")
        }
        if (kind == .lowPower || kind == .powered) && !config.profile.supportsToneTuning {
            throw RadioClientError.invalidInput("Tone tuning is only supported on IC-7300MK2")
        }

        state.isPTTArmed = false
        state.isTuning = true
        state.phase = .tuning
        tuneCancelled = false
        publishState()

        defer {
            state.isTuning = false
            if state.phase == .tuning {
                state.phase = .ready
            }
            tuneSleepTask = nil
            publishState()
        }

        switch kind {
        case .auto:
            _ = try await executeCIV([0x1C, 0x01, 0x02]) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x01)
            }
            let deadline = ContinuousClock.now.advanced(by: timing.autoTuneTimeout)
            while !tuneCancelled && ContinuousClock.now < deadline {
                try await sleepTune(for: .milliseconds(250))
                if tuneCancelled { break }
                let reply = try await executeCIV([0x1C, 0x01]) { frame in
                    Self.isSubcommandReply(frame, command: 0x1C, sub: 0x01)
                }
                if reply.payload.count >= 3, reply.payload[reply.payload.startIndex + 2] != 0x02 {
                    break
                }
            }
            if tuneCancelled {
                _ = try? await executeCIV([0x1C, 0x01, 0x01]) { frame in
                    frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x01)
                }
            }

        case .powered:
            try await executeToneTune(config: config, lowPower: false)

        case .lowPower:
            try await executeToneTune(config: config, lowPower: true)
        }
    }

    public func cancelTune() async {
        tuneCancelled = true
        tuneSleepTask?.cancel()
    }

    // MARK: - Handshake & Inbound Control Handling

    private func resetHandshakeProgress() {
        failHandshakeWaiter(with: RadioClientError.cancelled)
        handshakeStage = .idle
        loginReply = nil
        authOK = false
        discoveredRadio = nil
        streamGrant = nil
        pendingHandshakeError = nil
    }

    private func waitForHandshake(
        timeout: Duration,
        timeoutMessage: String,
        isSatisfied: () -> Bool
    ) async throws {
        if let err = pendingHandshakeError {
            pendingHandshakeError = nil
            throw err
        }
        if isSatisfied() {
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if let err = pendingHandshakeError {
                    pendingHandshakeError = nil
                    continuation.resume(throwing: err)
                    return
                }
                if isSatisfied() {
                    continuation.resume()
                    return
                }
                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    await self?.timeoutHandshakeWaiter(id: waiterID, message: timeoutMessage)
                }
                self.handshakeWaiter = HandshakeWaiter(id: waiterID, timeoutTask: timeoutTask, continuation: continuation)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelHandshakeWaiter(id: waiterID)
            }
        }
    }

    private func completeHandshakeWaiterIfSatisfied() {
        guard let waiter = handshakeWaiter else { return }
        if let err = pendingHandshakeError {
            pendingHandshakeError = nil
            handshakeWaiter = nil
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(throwing: err)
            return
        }
        let satisfied: Bool
        switch handshakeStage {
        case .awaitingLogin:
            satisfied = loginReply != nil
        case .awaitingAuthAndCaps:
            satisfied = authOK && discoveredRadio != nil
        case .awaitingStreamGrant:
            satisfied = streamGrant != nil
        case .idle, .ready:
            satisfied = false
        }
        if satisfied {
            handshakeWaiter = nil
            waiter.timeoutTask.cancel()
            waiter.continuation.resume()
        }
    }

    private func failHandshakeWaiter(with error: RadioClientError) {
        if let waiter = handshakeWaiter {
            handshakeWaiter = nil
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(throwing: error)
        } else {
            pendingHandshakeError = error
        }
    }

    private func timeoutHandshakeWaiter(id: UUID, message: String) {
        guard let waiter = handshakeWaiter, waiter.id == id else { return }
        handshakeWaiter = nil
        waiter.continuation.resume(throwing: RadioClientError.handshakeTimeout(message))
    }

    private func cancelHandshakeWaiter(id: UUID) {
        guard let waiter = handshakeWaiter, waiter.id == id else { return }
        handshakeWaiter = nil
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: RadioClientError.cancelled)
    }

    private func startControlConsumer(_ stream: UDPStreamActor) {
        controlEventTask?.cancel()
        controlEventTask = Task { [weak self] in
            for await event in stream.events {
                if Task.isCancelled { break }
                await self?.handleControlStreamEvent(event)
            }
        }
    }

    private func handleControlStreamEvent(_ event: UDPStreamEvent) async {
        switch event {
        case .payload(let pkt):
            await handleControlPayload(pkt)
        case .rttUpdated(let ms):
            state.rttMilliseconds = ms
            publishState()
        case .remoteDisconnected, .socketClosed:
            if handshakeStage != .ready && handshakeStage != .idle {
                failHandshakeWaiter(with: .disconnected("Control stream closed"))
            } else {
                await handleLinkLoss("Radio closed control connection")
            }
        }
    }

    private func handleControlPayload(_ pkt: Data) async {
        // 1. Login Response (0x60)
        if let login = RSBA1Packet.LoginResponse.parse(pkt) {
            if case .awaitingLogin(let expectedTok) = handshakeStage {
                if login.isAuthFailure {
                    failHandshakeWaiter(with: .authenticationFailed)
                    return
                }
                if login.tokRequest == expectedTok {
                    loginReply = login
                    completeHandshakeWaiterIfSatisfied()
                }
            }
            return
        }

        // 2. Token Response (0x40)
        if let resp = RSBA1Packet.TokenResponse.parse(pkt) {
            if resp.requestReply == 0x02 && resp.requestType == RSBA1Constants.tokenRenewMagic {
                switch handshakeStage {
                case .awaitingAuthAndCaps:
                    if resp.isRejected {
                        failHandshakeWaiter(with: .authenticationFailed)
                    } else if resp.responseCode == 0 {
                        authOK = true
                        completeHandshakeWaiterIfSatisfied()
                    }
                case .ready:
                    if resp.isRejected {
                        await handleRejectedTokenRenewal(resp)
                    }
                default:
                    break
                }
            }
            return
        }

        // 3. Capabilities (0x42 + N * 0x66)
        if let radios = RSBA1Packet.parseCapabilities(pkt) {
            if case .awaitingAuthAndCaps(let config) = handshakeStage {
                if let match = Self.matchRadio(radios, profile: config.profile) {
                    discoveredRadio = match
                    completeHandshakeWaiterIfSatisfied()
                } else {
                    failHandshakeWaiter(with: .protocolError("No matching \(config.profile.name) radio found"))
                }
            }
            return
        }

        // 4. ConnInfoNotice (0x90)
        if let notice = RSBA1Packet.ConnInfoNotice.parse(pkt) {
            switch handshakeStage {
            case .awaitingLogin, .awaitingAuthAndCaps:
                if notice.isBusy,
                   let config = activeConfig,
                   !notice.computerName.isEmpty,
                   notice.computerName != config.clientName,
                   let control = controlStream
                {
                    let idle = RSBA1Packet.control(
                        type: RSBA1Constants.pktTypeData,
                        sequence: notice.sequence,
                        senderID: await control.localSID,
                        receiverID: await control.remoteSID
                    )
                    try? await control.sendUntracked(idle)
                    failHandshakeWaiter(with: .radioBusy(notice.computerName))
                }
            case .awaitingStreamGrant(let config):
                guard notice.isBusy else { return }
                if notice.computerName == config.clientName || notice.computerName.isEmpty {
                    if let control = controlStream {
                        await control.updateSessionIDs(localSID: notice.receiverID, remoteSID: notice.senderID)
                    }
                    tokRequest = notice.tokRequest
                    token = notice.token
                    streamGrant = .ports(civ: config.defaultCIVPort, audio: config.defaultAudioPort)
                    completeHandshakeWaiterIfSatisfied()
                } else {
                    if let control = controlStream {
                        let idle = RSBA1Packet.control(
                            type: RSBA1Constants.pktTypeData,
                            sequence: notice.sequence,
                            senderID: await control.localSID,
                            receiverID: await control.remoteSID
                        )
                        try? await control.sendUntracked(idle)
                    }
                    failHandshakeWaiter(with: .radioBusy(notice.computerName))
                }
            default:
                break
            }
            return
        }

        // 5. StreamStatusPacket (0x50)
        if let status = RSBA1Packet.StreamStatusPacket.parse(pkt) {
            if case .awaitingStreamGrant(let config) = handshakeStage {
                if status.isRejected {
                    failHandshakeWaiter(with: .protocolError("Radio rejected stream request"))
                } else if status.isDisconnected {
                    failHandshakeWaiter(with: .disconnected("Radio disconnected"))
                } else {
                    let civPort = status.civPort != 0 ? status.civPort : config.defaultCIVPort
                    let audioPort = status.audioPort != 0 ? status.audioPort : config.defaultAudioPort
                    streamGrant = .ports(civ: civPort, audio: audioPort)
                    completeHandshakeWaiterIfSatisfied()
                }
            } else if handshakeStage == .ready {
                if status.isRejected {
                    eventContinuation.yield(.error(.protocolError("Radio rejected stream request")))
                } else if status.isDisconnected && !isDisconnecting {
                    await handleLinkLoss("Radio disconnected")
                }
            }
            return
        }
    }

    private func handleRejectedTokenRenewal(_ resp: RSBA1Packet.TokenResponse) async {
        guard let control = controlStream,
              let radio = discoveredRadio,
              let civ = civStream,
              let audio = audioStream
        else {
            return
        }
        tokRequest = resp.tokRequest
        token = resp.token
        if resp.receiverID != 0 || resp.senderID != 0 {
            await control.updateSessionIDs(localSID: resp.receiverID, remoteSID: resp.senderID)
        }
        let req = RSBA1Packet.streamRequest(
            senderID: await control.localSID,
            receiverID: await control.remoteSID,
            innerSeq: nextControlInnerSeq(),
            tokRequest: tokRequest,
            token: token,
            radio: radio,
            encodedUsername: encodedUsername,
            civLocalPort: await civ.boundLocalPort,
            audioLocalPort: await audio.boundLocalPort
        )
        try? await control.sendTracked(req)
        eventContinuation.yield(.log("Token renewal rejected; re-sent stream request"))
    }

    private static func matchRadio(
        _ radios: [RSBA1Packet.DiscoveredRadio],
        profile: RadioProfile
    ) -> RSBA1Packet.DiscoveredRadio? {
        radios.first { radio in
            radio.name == profile.name
                || radio.name.hasSuffix(profile.name)
                || (radios.count == 1 && radio.civAddress == profile.defaultCIVAddress)
        }
    }

    // MARK: - CI-V & Audio Consumers + Session Loops

    private func startCIVConsumer(_ stream: UDPStreamActor) {
        civEventTask?.cancel()
        civEventTask = Task { [weak self] in
            for await event in stream.events {
                if Task.isCancelled { break }
                await self?.handleCIVStreamEvent(event)
            }
        }
    }

    private func handleCIVStreamEvent(_ event: UDPStreamEvent) async {
        switch event {
        case .payload(let pkt):
            guard let civBytes = RSBA1Packet.parseCIVData(pkt) else { return }
            lastCIVReceivedAt = .now
            if civStallCount > 0 {
                civStallCount = 0
                eventContinuation.yield(.log("CI-V stream recovered."))
                if state.phase.hasOpenSession {
                    state.statusMessage = "Connected to \(state.connectedRadioName)"
                    publishState()
                }
            }
            let frames = civDefragmenter.feed(civBytes)
            for frame in frames {
                handleInboundCIVFrame(frame)
                await civEngine?.ingest(frame)
            }
        case .remoteDisconnected, .socketClosed:
            await handleLinkLoss("CI-V stream closed")
        case .rttUpdated:
            break
        }
    }

    private func startAudioConsumer(_ stream: UDPStreamActor) {
        audioEventTask?.cancel()
        audioEventTask = Task { [weak self] in
            for await event in stream.events {
                if Task.isCancelled { break }
                await self?.handleAudioStreamEvent(event)
            }
        }
    }

    private func handleAudioStreamEvent(_ event: UDPStreamEvent) async {
        switch event {
        case .payload(let pkt):
            guard let pcm = RSBA1Packet.parseAudioPayload(pkt) else { return }
            lastAudioReceivedAt = .now
            audioStallAlerted = false
            rxAudioContinuation.yield(pcm)
        case .remoteDisconnected, .socketClosed:
            await handleLinkLoss("Audio stream closed")
        case .rttUpdated:
            break
        }
    }

    private func handleInboundCIVFrame(_ frame: CIVFrame) {
        guard !frame.isAck && !frame.isNak else { return }
        let idx = frame.payload.startIndex
        let prevUnsupported = state.unsupportedModeCode
        let prevVoiceSupported = (state.unsupportedModeCode == nil) && state.mode.supportsVoicePTT
        let prevDataMode = state.dataMode
        let prevModeCode = state.modeCIVCode
        let prevFilter = state.filter
        var changed = false

        switch frame.command {
        case 0x00, 0x03:
            guard frame.payload.count >= 6 else { break }
            if let hz = CIVCodec.decodeFrequencyHz(Data(frame.payload.dropFirst().prefix(5))), state.frequencyHz != hz {
                state.frequencyHz = hz
                changed = true
            }
        case 0x01, 0x04:
            guard frame.payload.count >= 2 else { break }
            let modeByte = frame.payload[idx + 1]
            if let mode = RadioMode(civCode: modeByte) {
                if state.mode != mode || state.unsupportedModeCode != nil {
                    state.mode = mode
                    state.unsupportedModeCode = nil
                    if !mode.supportsDataMode && state.dataMode {
                        state.dataMode = false
                    }
                    changed = true
                }
            } else if state.unsupportedModeCode != modeByte {
                state.unsupportedModeCode = modeByte
                changed = true
            }
            if frame.payload.count >= 3 {
                let filter = Int(frame.payload[idx + 2])
                if state.filter != filter {
                    state.filter = filter
                    changed = true
                }
            }
        case 0x0F where frame.payload.count >= 2:
            let code = frame.payload[idx + 1]
            let parsed: SplitDuplexMode
            switch code {
            case 0x01: parsed = .split
            case 0x11: parsed = .dupMinus
            case 0x12: parsed = .dupPlus
            default: parsed = .off
            }
            if state.splitDuplexMode != parsed {
                state.splitDuplexMode = parsed
                changed = true
            }
        case 0x11 where frame.payload.count >= 2:
            let att = frame.payload[idx + 1] != 0
            if state.attenuatorEnabled != att {
                state.attenuatorEnabled = att
                changed = true
            }
        case 0x1A where frame.payload.count >= 3 && frame.payload[idx + 1] == 0x03:
            let index = CIVCodec.decodeBCDByte(frame.payload[idx + 2])
            if state.filterWidthIndex != index {
                state.filterWidthIndex = index
                changed = true
            }
        case 0x1A where frame.payload.count >= 3 && frame.payload[idx + 1] == 0x06:
            let dataMode = frame.payload[idx + 2] != 0
            if state.dataMode != dataMode {
                state.dataMode = dataMode
                changed = true
            }
        case 0x1A where frame.payload.count >= 3 && frame.payload[idx + 1] == 0x09:
            let ovf = frame.payload[idx + 2] != 0
            if state.ovfDetected != ovf {
                state.ovfDetected = ovf
                changed = true
            }
        case 0x1B where frame.payload.count >= 5 && (frame.payload[idx + 1] == 0x00 || frame.payload[idx + 1] == 0x01):
            if let tenths = CIVCodec.decodeCTCSSTenths(Data(frame.payload.dropFirst(2).prefix(3))),
               state.repeaterToneTenthsHz != tenths {
                state.repeaterToneTenthsHz = tenths
                changed = true
            }
        case 0x1C where frame.payload.count >= 3 && frame.payload[idx + 1] == 0x00:
            let tx = frame.payload[idx + 2] != 0
            if state.isTransmitting != tx {
                state.isTransmitting = tx
                changed = true
            }
            if !tx && state.transmitUncertain && !pttStartInFlight {
                state.transmitUncertain = false
                changed = true
            }
        case 0x1C where frame.payload.count >= 3 && frame.payload[idx + 1] == 0x01:
            let tuner = Int(frame.payload[idx + 2])
            if state.tunerState != tuner {
                state.tunerState = tuner
                changed = true
            }
        case 0x14 where frame.payload.count >= 4:
            let sub = frame.payload[idx + 1]
            if let raw = CIVCodec.decodeLevel0To255(Data(frame.payload.dropFirst(2).prefix(2))) {
                let pct = Int((Double(raw) / 255.0 * 100.0).rounded())
                if sub == 0x0A && (state.rfPowerRaw != raw || state.rfPowerPercent != pct) {
                    state.rfPowerRaw = raw
                    state.rfPowerPercent = pct
                    changed = true
                } else if sub == 0x02 && (state.rfGainRaw != raw || state.rfGainPercent != pct) {
                    state.rfGainRaw = raw
                    state.rfGainPercent = pct
                    changed = true
                } else if sub == 0x06 && (state.noiseReductionLevelRaw != raw || state.noiseReductionLevelPercent != pct) {
                    state.noiseReductionLevelRaw = raw
                    state.noiseReductionLevelPercent = pct
                    changed = true
                } else if sub == 0x12 && (state.noiseBlankerLevelRaw != raw || state.noiseBlankerLevelPercent != pct) {
                    state.noiseBlankerLevelRaw = raw
                    state.noiseBlankerLevelPercent = pct
                    changed = true
                }
            }
        case 0x15 where frame.payload.count >= 4:
            let sub = frame.payload[idx + 1]
            if let raw = CIVCodec.decodeLevel0To255(Data(frame.payload.dropFirst(2).prefix(2))) {
                let value = Int(raw)
                if sub == 0x02 && state.sMeterRaw != value {
                    state.sMeterRaw = value
                    changed = true
                } else if sub == 0x11 && (state.outputPowerRaw != value || !state.hasTxMeters) {
                    state.outputPowerRaw = value
                    state.hasTxMeters = true
                    changed = true
                } else if sub == 0x12 && (state.swrRaw != value || !state.hasTxMeters) {
                    state.swrRaw = value
                    state.hasTxMeters = true
                    changed = true
                }
            }
        case 0x16 where frame.payload.count >= 3:
            let sub = frame.payload[idx + 1]
            let raw = frame.payload[idx + 2]
            if sub == 0x02, let preamp = PreampMode(rawValue: raw), state.preamp != preamp {
                state.preamp = preamp
                changed = true
            } else if sub == 0x22 {
                let nb = raw != 0
                if state.noiseBlankerEnabled != nb {
                    state.noiseBlankerEnabled = nb
                    changed = true
                }
            } else if sub == 0x40 {
                let nr = raw != 0
                if state.noiseReductionEnabled != nr {
                    state.noiseReductionEnabled = nr
                    changed = true
                }
            } else if sub == 0x41 {
                let anf = raw != 0
                if state.autoNotchEnabled != anf {
                    state.autoNotchEnabled = anf
                    changed = true
                }
            } else if sub == 0x42 {
                let toneOn = raw != 0
                let updated: RepeaterToneMode = toneOn ? .tone : (state.repeaterToneMode == .tone ? .off : state.repeaterToneMode)
                if state.repeaterToneMode != updated {
                    state.repeaterToneMode = updated
                    changed = true
                }
            } else if sub == 0x43 {
                let tsqlOn = raw != 0
                let updated: RepeaterToneMode = tsqlOn ? .tsql : (state.repeaterToneMode == .tsql ? .off : state.repeaterToneMode)
                if state.repeaterToneMode != updated {
                    state.repeaterToneMode = updated
                    changed = true
                }
            } else if sub == 0x44 {
                let comp = raw != 0
                if state.compressorEnabled != comp {
                    state.compressorEnabled = comp
                    changed = true
                }
            }
        default:
            break
        }

        // The width belongs to the old mode and filter; the next poll reads the new one.
        if state.modeCIVCode != prevModeCode || state.filter != prevFilter || state.dataMode != prevDataMode {
            state.filterWidthIndex = nil
        }

        let nowVoiceSupported = (state.unsupportedModeCode == nil) && state.mode.supportsVoicePTT
        if (!nowVoiceSupported && prevVoiceSupported)
            || (state.unsupportedModeCode != nil && state.unsupportedModeCode != prevUnsupported) {
            if ownsVoicePTT {
                state.isPTTArmed = false
                Task { [weak self] in
                    await self?.autoDisarmAndStopPTT(reason: "Mode changed to non-voice mode")
                }
            } else if state.isPTTArmed {
                state.isPTTArmed = false
                changed = true
            }
        } else if state.dataMode != prevDataMode {
            if ownsVoicePTT {
                state.isPTTArmed = false
                Task { [weak self] in
                    await self?.autoDisarmAndStopPTT(reason: "DATA mode changed while transmitting")
                }
            } else {
                disarmIfVoicePathInvalid()
            }
        }

        if changed && state.phase.hasOpenSession {
            publishState()
        }
    }

    private func startSessionLoops() {
        tokenRenewalTask?.cancel()
        tokenRenewalTask = Task { [weak self] in
            guard let self else { return }
            let interval = self.timing.tokenRenewalInterval
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                await self.sendTokenRenewalTick()
            }
        }

        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            guard let self else { return }
            let checkStep = max(
                Duration.milliseconds(5),
                min(self.timing.civWatchdogInterval, self.timing.audioWatchdogInterval) / 2
            )
            while !Task.isCancelled {
                try? await Task.sleep(for: checkStep)
                if Task.isCancelled { break }
                await self.runWatchdogsTick()
            }
        }

        linkMonitorTask?.cancel()
        linkMonitorTask = Task { [weak self] in
            guard let self else { return }
            let step = max(
                Duration.milliseconds(5),
                min(self.timing.linkLossTimeout, self.timing.transmitLinkLossTimeout) / 10
            )
            var silentTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: step)
                if Task.isCancelled { break }
                // Two ticks, so datagrams queued during an OS pause are processed before judging.
                silentTicks = await self.isLinkSilent() ? silentTicks + 1 : 0
                if silentTicks >= 2 {
                    await self.handleLinkLoss("Lost contact with the radio")
                    break
                }
            }
        }

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let interval = await self.currentPollInterval()
                guard let interval else { break }
                try? await Task.sleep(for: max(.milliseconds(5), interval))
                if Task.isCancelled { break }
                await self.runPollTick()
            }
        }
    }

    private func sendTokenRenewalTick() async {
        guard state.phase.hasOpenSession, let control = controlStream else { return }
        let pkt = RSBA1Packet.tokenRequest(
            senderID: await control.localSID,
            receiverID: await control.remoteSID,
            magic: RSBA1Constants.tokenRenewMagic,
            innerSeq: nextControlInnerSeq(),
            tokRequest: tokRequest,
            token: token
        )
        try? await control.sendTracked(pkt)
    }

    /// Control pings are answered every 500 ms, so silence on all streams means the link is down.
    private func isLinkSilent() async -> Bool {
        guard state.phase.hasOpenSession else { return false }
        var newest: ContinuousClock.Instant?
        for stream in [controlStream, civStream, audioStream].compactMap({ $0 }) {
            let last = await stream.lastReceivedAt
            newest = max(newest ?? last, last)
        }
        guard let newest else { return false }
        let isKeyed = mayBeKeyed || state.isTransmitting || state.isTuning
        let limit = isKeyed ? min(timing.linkLossTimeout, timing.transmitLinkLossTimeout) : timing.linkLossTimeout
        return newest.duration(to: .now) >= limit
    }

    private func runWatchdogsTick() async {
        guard state.phase.hasOpenSession else { return }
        let now = ContinuousClock.now

        if lastCIVReceivedAt.duration(to: now) >= timing.civWatchdogInterval {
            lastCIVReceivedAt = now
            civStallCount += 1

            if civStallCount == 1 {
                eventContinuation.yield(.log("CI-V watchdog: requesting data start"))
            } else if civStallCount == 3 {
                state.statusMessage = "Radio is not answering"
                publishState()
            }

            if let civ = civStream {
                if civStallCount >= 3, !ownsVoicePTT, !ownsToneTune {
                    // Self-heal if the radio timed out the CI-V UDP session during an OS/network pause.
                    if let control = controlStream, let radio = discoveredRadio, let audio = audioStream {
                        let req = RSBA1Packet.streamRequest(
                            senderID: await control.localSID,
                            receiverID: await control.remoteSID,
                            innerSeq: nextControlInnerSeq(),
                            tokRequest: tokRequest,
                            token: token,
                            radio: radio,
                            encodedUsername: encodedUsername,
                            civLocalPort: await civ.boundLocalPort,
                            audioLocalPort: await audio.boundLocalPort
                        )
                        try? await control.sendTracked(req)
                    }
                    try? await civ.rehandshake()
                    civSendSeq = 0
                } else {
                    await civ.resetRxSequence()
                }

                let magic: UInt8 = (civStallCount.isMultiple(of: 2)) ? 0x05 : 0x04
                let reopen = RSBA1Packet.civOpenClose(
                    senderID: await civ.localSID,
                    receiverID: await civ.remoteSID,
                    sendSeq: nextCIVSeq(),
                    isClose: false,
                    openMagic: magic
                )
                try? await civ.sendTracked(reopen)
                try? await sendCIVFireAndForget([0x03])
            }
        }

        if lastAudioReceivedAt.duration(to: now) >= timing.audioWatchdogInterval {
            lastAudioReceivedAt = now
            if !audioStallAlerted {
                audioStallAlerted = true
                eventContinuation.yield(.log("Audio watchdog: RX audio stalled"))
            }
            if !ownsVoicePTT, !ownsToneTune, let audio = audioStream {
                try? await audio.rehandshake()
            }
        }
    }

    private func currentPollInterval() -> Duration? {
        guard state.phase.hasOpenSession else { return nil }
        return (state.phase == .transmitting || state.phase == .tuning)
            ? timing.txMeterPollInterval
            : timing.statusPollInterval
    }

    private func runPollTick() async {
        guard state.phase.hasOpenSession, let engine = civEngine else { return }
        guard !(await engine.hasPendingTransaction) else { return }

        var commands: [[UInt8]]
        if state.phase == .transmitting || state.phase == .tuning {
            commands = [[0x15, 0x11], [0x15, 0x12], [0x1C, 0x00]]
        } else {
            // Never raise power or change mode until the transmitter is known to be released.
            if state.tuneRestorePending, !state.transmitUncertain, state.phase == .ready, let config = activeConfig {
                try? await restorePendingTuneIfNeeded(config: config)
                return
            }
            idlePollCounter &+= 1
            if state.transmitUncertain {
                // Keep trying to release the transmitter until the radio reports receive.
                try? await sendCIVFireAndForget([0x1C, 0x00, 0x00])
            }
            if idlePollCounter.isMultiple(of: 4) {
                commands = [
                    [0x15, 0x02], [0x1A, 0x09], [0x03], [0x1C, 0x00],
                    [0x16, 0x02], [0x16, 0x22], [0x16, 0x40], [0x16, 0x41], [0x16, 0x44], [0x0F]
                ]
                if RadioMode.hasAdjustableWidth(civCode: state.modeCIVCode) {
                    commands.append([0x1A, 0x03])
                }
            } else {
                commands = [[0x15, 0x02], [0x1A, 0x09], [0x03], [0x1C, 0x00]]
            }
        }

        for cmd in commands {
            if !state.phase.hasOpenSession { break }
            try? await sendCIVFireAndForget(cmd)
        }
    }

    // MARK: - Initial Queries, Modulation & Tune Journaling

    private func waitForRadioBootAfterWake() async {
        for _ in 0..<6 {
            if (try? await executeCIV([0x03]) { $0.command == 0x03 || $0.command == 0x00 }) != nil {
                return
            }
            try? await Task.sleep(for: timing.civRetryInterval)
        }
    }

    private func queryInitialState(config: RadioConnectionConfig) async throws {
        idlePollCounter = 0
        civStallCount = 0
        audioStallAlerted = false
        do {
            _ = try await executeCIV([0x03]) { $0.command == 0x03 || $0.command == 0x00 }
        } catch RadioClientError.commandTimeout {
            throw RadioClientError.commandTimeout("The radio isn't answering. If it's in standby, use the Wake button.")
        }
        _ = try await executeCIV([0x04]) { $0.command == 0x04 || $0.command == 0x01 }
        _ = try await executeCIV([0x1A, 0x06]) { Self.isSubcommandReply($0, command: 0x1A, sub: 0x06) }
        if RadioMode.hasAdjustableWidth(civCode: state.modeCIVCode) {
            _ = try? await executeCIV([0x1A, 0x03]) { Self.isSubcommandReply($0, command: 0x1A, sub: 0x03) }
        }
        _ = try await executeCIV([0x1C, 0x00]) { Self.isSubcommandReply($0, command: 0x1C, sub: 0x00) }
        _ = try await executeCIV([0x14, 0x0A]) { Self.isSubcommandReply($0, command: 0x14, sub: 0x0A) }
        _ = try? await executeCIV([0x14, 0x02]) { Self.isSubcommandReply($0, command: 0x14, sub: 0x02) }
        _ = try? await executeCIV([0x14, 0x06]) { Self.isSubcommandReply($0, command: 0x14, sub: 0x06) }
        _ = try? await executeCIV([0x14, 0x12]) { Self.isSubcommandReply($0, command: 0x14, sub: 0x12) }
        _ = try await executeCIV([0x16, 0x02]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x02) }
        if config.profile.supportsAttenuator {
            _ = try? await executeCIV([0x11]) { $0.command == 0x11 }
        }
        _ = try await executeCIV([0x16, 0x22]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x22) }
        _ = try await executeCIV([0x16, 0x40]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x40) }
        _ = try? await executeCIV([0x16, 0x41]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x41) }
        _ = try? await executeCIV([0x16, 0x44]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x44) }
        _ = try? await executeCIV([0x1A, 0x09]) { Self.isSubcommandReply($0, command: 0x1A, sub: 0x09) }
        _ = try? await executeCIV([0x0F]) { $0.command == 0x0F }
        _ = try? await executeCIV([0x16, 0x42]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x42) }
        _ = try? await executeCIV([0x16, 0x43]) { Self.isSubcommandReply($0, command: 0x16, sub: 0x43) }
        _ = try? await executeCIV([0x1B, 0x00]) { Self.isSubcommandReply($0, command: 0x1B, sub: 0x00) }
    }

    private func configureModulationPathsOnConnect(config: RadioConnectionConfig) async throws {
        for path in ModulationPath.allCases {
            let enabled = (path == .data) ? state.managesDataMod : state.managesVoiceMod
            try await syncModulationPath(path, enabled: enabled, config: config)
        }
        refreshModRestorePending(config: config)
    }

    private func refreshModRestorePending(config: RadioConnectionConfig) {
        let map = (try? restoreStore.load()) ?? [:]
        state.modRestorePending = ModulationPath.allCases.contains { path in
            map[Self.modJournalKey(path, config: config)] != nil
        }
    }

    private static func safeRestoreModValue(_ candidate: UInt8?, profile: RadioProfile) -> UInt8 {
        guard let candidate, candidate != 0, candidate != profile.lanModValue else {
            return profile.micUSBModValue
        }
        return candidate
    }

    private func syncModulationPath(
        _ path: ModulationPath,
        enabled: Bool,
        config: RadioConnectionConfig
    ) async throws {
        let menuItem = path.menuItem(for: config.profile)
        let hi = UInt8((menuItem >> 8) & 0xFF)
        let lo = UInt8(menuItem & 0xFF)
        let key = Self.modJournalKey(path, config: config)
        let pending = try? restoreStore.originalUInt8(for: key)

        let readReply = try await executeCIV([0x1A, 0x05, hi, lo]) { frame in
            Self.isMenuReply(frame, hi: hi, lo: lo)
        }
        let current = Self.decodeMenuValue(readReply)
        updateModSource(path, value: current)

        if enabled {
            let explicitPref = (path == .data) ? dataModRestoreTargetPref : voiceModRestoreTargetPref
            let restoreTarget = Self.safeRestoreModValue(explicitPref ?? pending ?? current, profile: config.profile)
            if pending != restoreTarget {
                try restoreStore.record(restoreTarget, for: key)
            }
            if current != config.profile.lanModValue {
                let lanBCD = CIVCodec.bcdByte(Int(config.profile.lanModValue))
                _ = try await executeCIV([0x1A, 0x05, hi, lo, lanBCD]) { frame in
                    frame.isAck || Self.isMenuReply(frame, hi: hi, lo: lo)
                }
                let confirmReply = try await executeCIV([0x1A, 0x05, hi, lo]) { frame in
                    Self.isMenuReply(frame, hi: hi, lo: lo)
                }
                updateModSource(path, value: Self.decodeMenuValue(confirmReply))
            }
        } else if pending != nil || current == config.profile.lanModValue {
            let explicitPref = (path == .data) ? dataModRestoreTargetPref : voiceModRestoreTargetPref
            let restoreTarget = Self.safeRestoreModValue(explicitPref ?? pending, profile: config.profile)
            let targetBCD = CIVCodec.bcdByte(Int(restoreTarget))
            _ = try await executeCIV([0x1A, 0x05, hi, lo, targetBCD]) { frame in
                frame.isAck || Self.isMenuReply(frame, hi: hi, lo: lo)
            }
            let confirmReply = try await executeCIV([0x1A, 0x05, hi, lo]) { frame in
                Self.isMenuReply(frame, hi: hi, lo: lo)
            }
            updateModSource(path, value: Self.decodeMenuValue(confirmReply))
            try? restoreStore.record(nil, for: key)
        }
    }

    private func restoreModulationPathsOnDisconnect(config: RadioConnectionConfig) async {
        for path in ModulationPath.allCases {
            let key = Self.modJournalKey(path, config: config)
            let pending = try? restoreStore.originalUInt8(for: key)
            let managesPath = (path == .data) ? state.managesDataMod : state.managesVoiceMod
            let currentSource = (path == .data) ? state.dataModSource : state.voiceModSource
            guard pending != nil || managesPath || currentSource == config.profile.lanModValue else {
                continue
            }

            let explicitPref = (path == .data) ? dataModRestoreTargetPref : voiceModRestoreTargetPref
            let target = Self.safeRestoreModValue(explicitPref ?? pending, profile: config.profile)
            let menuItem = path.menuItem(for: config.profile)
            let hi = UInt8((menuItem >> 8) & 0xFF)
            let lo = UInt8(menuItem & 0xFF)
            let targetBCD = CIVCodec.bcdByte(Int(target))
            if (try? await executeCIV([0x1A, 0x05, hi, lo, targetBCD]) { frame in
                frame.isAck || Self.isMenuReply(frame, hi: hi, lo: lo)
            }) != nil {
                updateModSource(path, value: target)
                try? restoreStore.record(nil, for: key)
            }
        }
    }

    private func executeToneTune(config: RadioConnectionConfig, lowPower: Bool) async throws {
        let requiredPath: ModulationPath = lowPower ? .voice : (state.dataMode ? .data : .voice)
        let managesRequired = (requiredPath == .data) ? state.managesDataMod : state.managesVoiceMod
        let currentSource = (requiredPath == .data) ? state.dataModSource : state.voiceModSource
        guard managesRequired, currentSource == config.profile.lanModValue else {
            throw RadioClientError.transmitLocked("Tone tuning requires \(requiredPath.label) set to LAN")
        }

        let origMode = state.unsupportedModeCode ?? state.mode.civCode
        let origData: UInt8 = state.dataMode ? 1 : 0
        let origFilter = UInt8(clamping: max(1, state.filter))
        let origPower = state.rfPowerRaw
        guard !state.tuneRestorePending else {
            throw RadioClientError.transmitLocked("Tune settings restore is pending")
        }

        if lowPower {
            let keys = Self.tuneJournalKeys(config: config)
            try restoreStore.update([
                keys.mode: Int(origMode),
                keys.data: Int(origData),
                keys.filter: Int(origFilter),
                keys.power: Int(origPower)
            ])
        }

        // From here every failure must go through cleanup: settings may be changed or the radio keyed.
        do {
            try await prepareAndSendTuneTone(lowPower: lowPower, origData: origData, origFilter: origFilter)
        } catch {
            await cleanupToneTune(config: config, lowPower: lowPower)
            throw error
        }
        await cleanupToneTune(config: config, lowPower: lowPower)
    }

    private func prepareAndSendTuneTone(lowPower: Bool, origData: UInt8, origFilter: UInt8) async throws {
        if lowPower {
            let lowPowerPayload = [UInt8(0x14), 0x0A] + CIVCodec.encodeLevel0To255(38)
            _ = try await executeCIV(lowPowerPayload) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x0A)
            }
            _ = try await executeCIV([0x06, RadioMode.am.civCode, origFilter]) { frame in
                frame.isAck || frame.command == 0x01 || frame.command == 0x04
            }
            if origData != 0 {
                _ = try await executeCIV([0x1A, 0x06, 0x00, 0x00]) { frame in
                    frame.isAck || Self.isSubcommandReply(frame, command: 0x1A, sub: 0x06)
                }
            }
        }

        guard !tuneCancelled else { return }
        ownsToneTune = true
        _ = try await executeCIV([0x1C, 0x00, 0x01]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x00, expectedValue: 0x01)
        }
        state.isTransmitting = true
        publishState()

        let toneFrame = Self.make1kHzSineFrame1920(amplitude: 4096)
        try await sendTxPCM48kMono16(toneFrame)
        _ = try await executeCIV([0x1C, 0x01, 0x02]) { frame in
            frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x01)
        }

        let deadline = ContinuousClock.now.advanced(by: timing.toneTuneDuration)
        while !tuneCancelled && ContinuousClock.now < deadline {
            try await sendTxPCM48kMono16(toneFrame)
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { break }
            try await sleepTune(for: min(.milliseconds(20), remaining))
        }
    }

    private func cleanupToneTune(config: RadioConnectionConfig, lowPower: Bool) async {
        let mayHaveKeyed = ownsToneTune
        ownsToneTune = false
        txPCMBuffer.removeAll(keepingCapacity: true)
        // The session is going or gone: teardown sends the unkey, and the journal survives for next connect.
        guard state.phase.hasOpenSession else { return }

        if mayHaveKeyed {
            await unkeyRadio(reason: "Tune finished")
            state.isTransmitting = false
        }
        if tuneCancelled, mayHaveKeyed {
            _ = try? await executeCIV([0x1C, 0x01, 0x01]) { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1C, sub: 0x01)
            }
        }
        if lowPower, state.transmitUncertain {
            state.tuneRestorePending = true
        } else if lowPower, state.phase.hasOpenSession {
            try? await restorePendingTuneIfNeeded(config: config)
        }
    }

    /// Restores journaled pre-tune settings. Whatever the radio does not confirm stays journaled,
    /// keeps `tuneRestorePending` set, and is retried by the status poll and the next connect.
    private func restorePendingTuneIfNeeded(config: RadioConnectionConfig) async throws {
        let keys = Self.tuneJournalKeys(config: config)
        let map = (try? restoreStore.load()) ?? [:]
        let hasAny = map[keys.mode] != nil || map[keys.data] != nil || map[keys.filter] != nil || map[keys.power] != nil
        guard hasAny else {
            state.tuneRestorePending = false
            return
        }

        state.tuneRestorePending = true
        publishState()

        func saved(_ key: String) -> UInt8? { map[key].flatMap { UInt8(exactly: $0) } }
        let filter = saved(keys.filter) ?? UInt8(clamping: max(1, state.filter))
        var allRestored = true

        if let power = saved(keys.power) {
            let payload = [UInt8(0x14), 0x0A] + CIVCodec.encodeLevel0To255(power)
            if await restoreSetting(payload, matchReply: { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x14, sub: 0x0A)
            }) {
                state.rfPowerRaw = power
                state.rfPowerPercent = Int((Double(power) / 255.0 * 100.0).rounded())
                try? restoreStore.update([:], removing: [keys.power])
            } else {
                allRestored = false
            }
        }
        if allRestored, let mode = saved(keys.mode) {
            if await restoreSetting([0x06, mode, filter], matchReply: { frame in
                frame.isAck || frame.command == 0x01 || frame.command == 0x04
            }) {
                if let parsedMode = RadioMode(civCode: mode) {
                    state.mode = parsedMode
                    state.unsupportedModeCode = nil
                } else {
                    state.unsupportedModeCode = mode
                }
                state.filter = Int(filter)
            } else {
                allRestored = false
            }
        }
        if allRestored, let dataMode = saved(keys.data) {
            let dataCmd: [UInt8] = dataMode != 0 ? [0x1A, 0x06, 0x01, filter] : [0x1A, 0x06, 0x00, 0x00]
            if await restoreSetting(dataCmd, matchReply: { frame in
                frame.isAck || Self.isSubcommandReply(frame, command: 0x1A, sub: 0x06)
            }) {
                state.dataMode = dataMode != 0
            } else {
                allRestored = false
            }
        }

        if allRestored {
            try? restoreStore.update([:], removing: [keys.mode, keys.data, keys.filter, keys.power])
            state.tuneRestorePending = false
        }
        publishState()
    }

    /// Returns false only when the outcome is unknown and worth retrying. An explicit radio
    /// rejection is final: retrying would fail forever and keep PTT locked.
    private func restoreSetting(
        _ command: [UInt8],
        matchReply: @escaping @Sendable (CIVFrame) -> Bool
    ) async -> Bool {
        do {
            _ = try await executeCIV(command, matchReply: matchReply)
            return true
        } catch RadioClientError.protocolError(let message) {
            eventContinuation.yield(.log("Could not restore a pre-tune setting: \(message)"))
            return true
        } catch {
            return false
        }
    }

    // MARK: - CI-V Execution & Helpers

    private func executeCIV(
        _ command: [UInt8],
        matchReply: @escaping @Sendable (CIVFrame) -> Bool
    ) async throws -> CIVFrame {
        guard let engine = civEngine, let civ = civStream else {
            throw RadioClientError.disconnected("CI-V stream is not connected")
        }
        let address = state.civAddress
        return try await engine.execute(
            command: command,
            radioAddress: address,
            send: { [weak self] encodedCIV in
                guard let self else { throw RadioClientError.cancelled }
                try await self.sendEncodedCIV(encodedCIV, on: civ)
            },
            matchReply: matchReply
        )
    }

    private func sendCIVFireAndForget(_ command: [UInt8]) async throws {
        guard let engine = civEngine, let civ = civStream else {
            throw RadioClientError.disconnected("CI-V stream is not connected")
        }
        let address = state.civAddress
        try await engine.sendFireAndForget(command: command, radioAddress: address) { [weak self] encodedCIV in
            guard let self else { throw RadioClientError.cancelled }
            try await self.sendEncodedCIV(encodedCIV, on: civ)
        }
    }

    private func sendEncodedCIV(_ payload: Data, on civ: UDPStreamActor) async throws {
        let packet = RSBA1Packet.civData(
            senderID: await civ.localSID,
            receiverID: await civ.remoteSID,
            sendSeq: nextCIVSeq(),
            payload: payload
        )
        try await civ.sendTracked(packet)
    }

    private func handleMaxTransmitReached() async {
        pttTimeoutTask = nil
        guard ownsVoicePTT else { return }
        await autoDisarmAndStopPTT(reason: "Maximum transmit time reached")
    }

    private func autoDisarmAndStopPTT(reason: String) async {
        state.isPTTArmed = false
        guard ownsVoicePTT || state.isTransmitting else {
            publishState()
            return
        }
        await stopPTT(reason: reason, forceRadioUnkey: false)
        eventContinuation.yield(.pttAutoStopped(reason))
    }

    private func sleepTune(for duration: Duration) async throws {
        let sleepTask = Task<Void, Never> {
            try? await Task.sleep(for: duration)
        }
        tuneSleepTask = sleepTask
        await sleepTask.value
    }

    private func requireReadyForControl() throws -> RadioConnectionConfig {
        guard let config = activeConfig, state.phase.hasOpenSession else {
            throw RadioClientError.disconnected("Radio is not connected")
        }
        guard state.phase == .ready && !ownsVoicePTT && !state.isTuning else {
            throw RadioClientError.transmitLocked("Control unavailable while transmitting or tuning")
        }
        return config
    }

    private func requireVoiceTransmitPrerequisites() throws -> RadioConnectionConfig {
        guard let config = activeConfig, state.phase.hasOpenSession else {
            throw RadioClientError.disconnected("Radio is not connected")
        }
        guard state.phase == .ready else {
            throw RadioClientError.transmitLocked("Radio is not ready for voice transmit")
        }
        guard !state.isTransmitting else {
            throw RadioClientError.transmitLocked("Transmitter is already keyed")
        }
        guard !state.isTuning else {
            throw RadioClientError.transmitLocked("Cannot transmit while tuning")
        }
        guard !state.transmitUncertain else {
            throw RadioClientError.transmitLocked("Transmitter release is unconfirmed")
        }
        guard !state.tuneRestorePending else {
            throw RadioClientError.transmitLocked("Tune settings restore is pending")
        }
        guard state.unsupportedModeCode == nil, state.mode.supportsVoicePTT else {
            throw RadioClientError.transmitLocked("Voice PTT is not available in \(state.operatingModeDisplay) mode")
        }
        return config
    }

    private func verifyActiveVoicePath(config: RadioConnectionConfig) throws {
        let activePath: ModulationPath = state.dataMode ? .data : .voice
        let manages = (activePath == .data) ? state.managesDataMod : state.managesVoiceMod
        let source = (activePath == .data) ? state.dataModSource : state.voiceModSource
        guard manages else {
            throw RadioClientError.transmitLocked("\(activePath.label) management is disabled")
        }
        guard source == config.profile.lanModValue else {
            throw RadioClientError.transmitLocked("\(activePath.label) source is not set to LAN")
        }
    }

    private func disarmIfVoicePathInvalid() {
        guard state.isPTTArmed else { return }
        if state.unsupportedModeCode != nil || !state.mode.supportsVoicePTT {
            state.isPTTArmed = false
            return
        }
        guard let config = activeConfig else {
            state.isPTTArmed = false
            return
        }
        if (try? verifyActiveVoicePath(config: config)) == nil {
            state.isPTTArmed = false
        }
    }

    private func updateModSource(_ path: ModulationPath, value: UInt8?) {
        switch path {
        case .data: state.dataModSource = value
        case .voice: state.voiceModSource = value
        }
    }

    private func cleanupAfterConnectFailure(_ error: Error) async {
        let loggedIn = token != 0
        cancelSessionTasks()
        failHandshakeWaiter(with: (error as? RadioClientError) ?? .protocolError(error.localizedDescription))
        await civEngine?.cancelAll()
        civEngine = nil

        audioEventTask?.cancel()
        audioEventTask = nil
        civEventTask?.cancel()
        civEventTask = nil
        controlEventTask?.cancel()
        controlEventTask = nil

        // Detach everything before suspending, so a new connect never has its streams cleared here.
        let generation = sessionGeneration
        let (audio, civ, control) = (audioStream, civStream, controlStream)
        (audioStream, civStream, controlStream) = (nil, nil, nil)
        let (sessionToken, sessionTokRequest, innerSeq) = (token, tokRequest, nextControlInnerSeq())
        token = 0

        await audio?.stop(sendDisconnect: loggedIn)
        await civ?.stop(sendDisconnect: loggedIn)
        if let control {
            if loggedIn {
                // Release the session so the radio isn't left busy.
                let removeToken = RSBA1Packet.tokenRequest(
                    senderID: await control.localSID,
                    receiverID: await control.remoteSID,
                    magic: RSBA1Constants.tokenRemoveMagic,
                    innerSeq: innerSeq,
                    tokRequest: sessionTokRequest,
                    token: sessionToken
                )
                try? await control.sendTracked(removeToken)
            }
            await control.stop(sendDisconnect: loggedIn)
        }
        guard generation == sessionGeneration else { return }

        activeConfig = nil
        encodedUsername = Data()
        handshakeStage = .idle
        state.isPTTArmed = false
        state.isTransmitting = false
        state.isTuning = false
        state.phase = .failed
        state.statusMessage = error.localizedDescription
        publishState()
    }

    private func cancelSessionTasks() {
        tokenRenewalTask?.cancel()
        tokenRenewalTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        pollTask?.cancel()
        pollTask = nil
        pttTimeoutTask?.cancel()
        pttTimeoutTask = nil
        linkMonitorTask?.cancel()
        linkMonitorTask = nil
    }

    private func nextControlInnerSeq() -> UInt16 {
        defer { controlInnerSeq &+= 1 }
        return controlInnerSeq
    }

    private func nextCIVSeq() -> UInt16 {
        defer { civSendSeq &+= 1 }
        return civSendSeq
    }

    private func publishState() {
        eventContinuation.yield(.stateChanged(state))
    }

    private static func modJournalKey(_ path: ModulationPath, config: RadioConnectionConfig) -> String {
        "\(config.profile.name)@\(config.host):\(path.journalSuffix)"
    }

    private static func tuneJournalKeys(
        config: RadioConnectionConfig
    ) -> (mode: String, data: String, filter: String, power: String) {
        let prefix = "\(config.profile.name)@\(config.host):"
        return (
            mode: prefix + "TUNE_MODE",
            data: prefix + "TUNE_DATA",
            filter: prefix + "TUNE_FILTER",
            power: prefix + "TUNE_POWER"
        )
    }

    private static func isSubcommandReply(
        _ frame: CIVFrame,
        command: UInt8,
        sub: UInt8,
        expectedValue: UInt8? = nil
    ) -> Bool {
        let idx = frame.payload.startIndex
        guard frame.command == command, frame.payload.count >= 3, frame.payload[idx + 1] == sub else {
            return false
        }
        if let expectedValue {
            return frame.payload[idx + 2] == expectedValue
        }
        return true
    }

    private static func isMenuReply(_ frame: CIVFrame, hi: UInt8, lo: UInt8) -> Bool {
        let idx = frame.payload.startIndex
        return frame.command == 0x1A
            && frame.payload.count >= 5
            && frame.payload[idx + 1] == 0x05
            && frame.payload[idx + 2] == hi
            && frame.payload[idx + 3] == lo
    }

    private static func decodeMenuValue(_ frame: CIVFrame) -> UInt8? {
        guard frame.payload.count >= 5 else { return nil }
        return CIVCodec.decodeBCDByte(frame.payload[frame.payload.startIndex + 4]).map(UInt8.init)
    }

    private static func make1kHzSineFrame1920(amplitude: Int16) -> Data {
        var data = Data(count: RSBA1Constants.txPCMFrameBytes)
        let sampleCount = RSBA1Constants.txPCMFrameBytes / 2
        for i in 0..<sampleCount {
            let angle = 2.0 * Double.pi * 1000.0 * Double(i) / 48_000.0
            let sample = Int16((sin(angle) * Double(amplitude)).rounded())
            data.writeU16LE(UInt16(bitPattern: sample), at: i * 2)
        }
        return data
    }
}
