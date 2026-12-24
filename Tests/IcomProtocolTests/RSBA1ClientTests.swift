// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomProtocol

@Suite("RSBA1ClientActor Session Engine & Safety Tests")
struct RSBA1ClientTests {
    // MARK: - Helpers

    private func makeTiming(
        loginTimeout: Duration = .milliseconds(400),
        streamGrantTimeout: Duration = .milliseconds(400),
        tokenRenewalInterval: Duration = .seconds(30),
        civWatchdogInterval: Duration = .seconds(30),
        audioWatchdogInterval: Duration = .seconds(30),
        statusPollInterval: Duration = .seconds(30),
        txMeterPollInterval: Duration = .seconds(30),
        maxTransmitDuration: Duration = .seconds(30),
        civRetryInterval: Duration = .milliseconds(30),
        toneTuneDuration: Duration = .milliseconds(60),
        autoTuneTimeout: Duration = .milliseconds(400),
        linkLossTimeout: Duration = .seconds(30),
        transmitLinkLossTimeout: Duration = .seconds(30)
    ) -> RSBA1TimingConfig {
        RSBA1TimingConfig(
            loginTimeout: loginTimeout,
            streamGrantTimeout: streamGrantTimeout,
            tokenRenewalInterval: tokenRenewalInterval,
            civWatchdogInterval: civWatchdogInterval,
            audioWatchdogInterval: audioWatchdogInterval,
            statusPollInterval: statusPollInterval,
            txMeterPollInterval: txMeterPollInterval,
            maxTransmitDuration: maxTransmitDuration,
            civRetryInterval: civRetryInterval,
            toneTuneDuration: toneTuneDuration,
            autoTuneTimeout: autoTuneTimeout,
            linkLossTimeout: linkLossTimeout,
            transmitLinkLossTimeout: transmitLinkLossTimeout,
            streamConfigProvider: { kind in
                UDPStreamConfig(
                    kind: kind,
                    sendsPeriodicIdle: false,
                    includesIdleInRxSequence: kind != .audio,
                    pingInterval: .seconds(30),
                    activeIdleInterval: .seconds(30),
                    quietIdleInterval: .seconds(30),
                    retransmitTickInterval: .milliseconds(25),
                    handshakeRetryInterval: .milliseconds(25),
                    maxHandshakeAttempts: 4
                )
            }
        )
    }

    private func makeTempStore() -> RestoreStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rsba1-test-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("restore.json", isDirectory: false)
        return RestoreStore(url: url)
    }

    private func makeConfig(
        profile: RadioProfile = .ic7300mk2,
        host: String = "192.168.1.50",
        clientName: String = "test-ios"
    ) -> RadioConnectionConfig {
        RadioConnectionConfig(
            host: host,
            controlPort: 50001,
            defaultCIVPort: 50002,
            defaultAudioPort: 50003,
            profile: profile,
            username: "op1",
            password: "beer",
            clientName: clientName
        )
    }

    // MARK: - Connection, Capabilities, Ordering & Errors

    @Test("Connects to X-IC-705 via 0x50 StreamStatusPacket with dynamic ports and pre-bound local ports")
    func connectIC705ViaStreamStatus() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "X-IC-705",
            advertisedCIVAddress: 0xA4,
            dynamicCIVPort: 51_102,
            dynamicAudioPort: 51_103
        )
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic705))

        let req = try #require(await radio.capturedStreamRequests.first)
        let sentCIVLocalPort = req.readU32BE(at: 0x7C)
        let sentAudioLocalPort = req.readU32BE(at: 0x80)
        #expect(sentCIVLocalPort > 0)
        #expect(sentAudioLocalPort > 0)
        #expect(sentCIVLocalPort != sentAudioLocalPort)

        #expect(await radio.civSocket.connectedRemotePort == 51_102)
        #expect(await radio.audioSocket.connectedRemotePort == 51_103)

        let eventsTask = Task {
            for await event in client.events {
                if case .stateChanged(let state) = event, state.phase == .ready {
                    return state
                }
            }
            return RadioState()
        }
        let readyState = await eventsTask.value
        #expect(readyState.connectedRadioName == "X-IC-705")
        #expect(readyState.civAddress == 0xA4)
        #expect(readyState.isPTTArmed == false)
        #expect(readyState.dataModSource == RadioProfile.ic705.lanModValue)
        #expect(readyState.voiceModSource == RadioProfile.ic705.lanModValue)

        await client.disconnect()
    }

    @Test("Connects to IC-7300MK2 with Capabilities before TokenResponse(0x05) and via 0x90 ConnInfoNotice grant")
    func connectCapabilitiesFirstAndConnInfoGrant() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            capabilitiesBeforeTokenAuth: true,
            grantViaConnInfoNotice: true
        )
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2, clientName: "ipad-shack"))

        #expect(await radio.civSocket.connectedRemotePort == 50002)
        #expect(await radio.audioSocket.connectedRemotePort == 50003)
        #expect(await radio.controlSocket.connectedRemotePort == 50001)

        // Verify ConnInfoNotice updated control stream SIDs for subsequent packets (like disconnect token removal).
        await client.disconnect()
        let lastControlPackets = await radio.controlSocket.sentDatagrams
        #expect(lastControlPackets.contains { $0.count == RSBA1Constants.tokenSize && $0[0x15] == RSBA1Constants.tokenRemoveMagic })
        let tokenRemoval = try #require(lastControlPackets.last { $0.count == RSBA1Constants.tokenSize })
        #expect(tokenRemoval.readU32BE(at: 8) == 0xBEEF_9901)
        #expect(tokenRemoval.readU32BE(at: 12) == 0xCAFE_9902)
    }

    @Test("Connects cleanly when TokenResponse(0x05) arrives before Capabilities")
    func connectTokenAuthBeforeCapabilities() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            capabilitiesBeforeTokenAuth: false,
            grantViaConnInfoNotice: false
        )
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        await client.disconnect()
    }

    @Test("Throws authenticationFailed on 0xFEFFFFFF login error")
    func authenticationFailed() async {
        let radio = SimulatedRSBA1Radio(failAuthOnLogin: true)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        do {
            try await client.connect(config: makeConfig())
            Issue.record("Expected authenticationFailed")
        } catch let err as RadioClientError {
            #expect(err == .authenticationFailed)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Throws radioBusy and sends untracked 16B idle when another computer owns radio in 0x90")
    func radioBusyBeforeStreamRequest() async {
        let radio = SimulatedRSBA1Radio(busyBeforeStreamRequestBy: "SHACK-PC")
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        do {
            try await client.connect(config: makeConfig(clientName: "mobile-ios"))
            Issue.record("Expected radioBusy")
        } catch let err as RadioClientError {
            #expect(err == .radioBusy("SHACK-PC"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let idles = await radio.capturedUntrackedIdleSeqs
        #expect(idles.contains(0x0042))
    }

    // MARK: - PTT Unlock Gate, TX Split & Safety Cutoffs

    @Test("PTT unlock gate blocks un-armed startPTT and splits 1920B TX PCM into 1388B + 580B packets when armed")
    func pttUnlockGateAndTxAudioSplit() async throws {
        let radio = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))

        // Must refuse startPTT() while disarmed and send ZERO 1C 00 01 commands.
        do {
            try await client.startPTT()
            Issue.record("Expected transmitLocked when PTT is not armed")
        } catch let err as RadioClientError {
            guard case .transmitLocked = err else {
                Issue.record("Expected transmitLocked, got \(err)")
                return
            }
        }
        let commandsBeforeArm = await radio.capturedCIVCommands
        #expect(!commandsBeforeArm.contains([0x1C, 0x00, 0x01]))

        // Arm Voice -> startPTT -> send 1920B PCM -> stopPTT.
        try await client.setPTTArmed(true)
        try await client.startPTT()
        #expect(await radio.isTransmitting == true)

        let pcm = Data((0..<RSBA1Constants.txPCMFrameBytes).map { UInt8($0 & 0xFF) })
        try await client.sendTxPCM48kMono16(pcm)

        let txPackets = await radio.capturedAudioPackets
        #expect(txPackets.count == 2)
        #expect(txPackets[0].count == 1388)
        #expect(txPackets[1].count == 580)
        #expect(RSBA1Packet.parseAudioPayload(txPackets[0]) == Data(pcm.prefix(1364)))
        #expect(RSBA1Packet.parseAudioPayload(txPackets[1]) == Data(pcm.suffix(556)))

        await client.stopPTT(reason: "Operator released PTT", forceRadioUnkey: false)
        #expect(await radio.isTransmitting == false)
        let allCommands = await radio.capturedCIVCommands
        #expect(allCommands.contains([0x1C, 0x00, 0x01]))
        #expect(allCommands.contains([0x1C, 0x00, 0x00]))

        await client.disconnect()
    }

    @Test("maxTransmitDuration expiry auto-unkeys, disarms PTT, and emits pttAutoStopped")
    func pttMaxDurationSafetyCutoff() async throws {
        let radio = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming(maxTransmitDuration: .milliseconds(100))
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        try await client.setPTTArmed(true)
        try await client.startPTT()

        var sawTransmitting = false
        var sawAutoStopped = false
        var disarmedAfterCutoff = false
        for await event in client.events {
            switch event {
            case .pttAutoStopped(let reason):
                #expect(reason == "Maximum transmit time reached")
                sawAutoStopped = true
            case .stateChanged(let state):
                if state.phase == .transmitting && state.isTransmitting {
                    sawTransmitting = true
                } else if sawTransmitting && !state.isTransmitting && !state.isPTTArmed && state.phase == .ready {
                    disarmedAfterCutoff = true
                }
            default:
                break
            }
            if sawAutoStopped && disarmedAfterCutoff {
                break
            }
        }

        #expect(sawAutoStopped)
        #expect(disarmedAfterCutoff)
        #expect(await radio.isTransmitting == false)

        await client.disconnect()
    }

    @Test("Unconfirmed unkey sets transmitUncertain = true and locks PTT")
    func unconfirmedUnkeyLocksPTT() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            dropUnkeyReplies: true
        )
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming(civRetryInterval: .milliseconds(20))
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        try await client.setPTTArmed(true)
        try await client.startPTT()

        await client.stopPTT(reason: "Release", forceRadioUnkey: false)

        var sawUncertainState = false
        var sawTimeoutError = false
        for await event in client.events {
            switch event {
            case .stateChanged(let state) where state.transmitUncertain && !state.isPTTArmed:
                sawUncertainState = true
            case .error(.commandTimeout):
                sawTimeoutError = true
            default:
                break
            }
            if sawUncertainState && sawTimeoutError {
                break
            }
        }
        #expect(sawUncertainState)
        #expect(sawTimeoutError)

        do {
            try await client.setPTTArmed(true)
            Issue.record("Expected transmitLocked when transmitUncertain is true")
        } catch let err as RadioClientError {
            guard case .transmitLocked = err else {
                Issue.record("Expected transmitLocked, got \(err)")
                return
            }
        }

        await client.disconnect()
    }

    // MARK: - Watchdog & Token Renewal Recovery

    @Test("CI-V silence watchdog automatically sends 0xC0 civOpenClose(isClose: false)")
    func civSilenceWatchdog() async throws {
        let radio = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming(civWatchdogInterval: .milliseconds(80))
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        let initialOpens = await radio.capturedCIVOpenClose.filter { !$0.isClose }.count
        #expect(initialOpens >= 1)

        var sawWatchdogLog = false
        for await event in client.events {
            if case .log(let msg) = event, msg.contains("CI-V watchdog") {
                sawWatchdogLog = true
                break
            }
        }
        #expect(sawWatchdogLog)

        let totalOpens = await radio.capturedCIVOpenClose.filter { !$0.isClose }.count
        #expect(totalOpens > initialOpens)

        await client.disconnect()
    }

    @Test("Token renewal sends 0x40 magic=0x05 and recovers from 0xFFFFFFFF rejection by re-sending streamRequest")
    func tokenRenewalAndRejectionRecovery() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            rejectTokenRenewalOnce: true
        )
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming(tokenRenewalInterval: .milliseconds(80))
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        #expect(await radio.capturedStreamRequests.count == 1)

        var sawRecoveryLog = false
        for await event in client.events {
            if case .log(let msg) = event, msg.contains("re-sent stream request") {
                sawRecoveryLog = true
                break
            }
        }
        #expect(sawRecoveryLog)
        #expect(await radio.capturedStreamRequests.count >= 2)

        await client.disconnect()
    }

    // MARK: - Durable RestoreStore, Clean Disconnect & Low-Power Tune

    @Test("Durable RestoreStore saves originals on connect, restores on disconnect, and recovers crashed journals on next connect")
    func durableRestoreStoreAndDisconnectLifecycle() async throws {
        let store = makeTempStore()
        let config = makeConfig(profile: .ic7300mk2, host: "192.168.1.99")

        // 1. Connect saves original DATA MOD (2) & coerces MIC (0) to MIC+USB (3) before writing LAN (5).
        let radio1 = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialDataMod: 2,
            initialVoiceMod: 0
        )
        await radio1.installHooks()
        let client1 = RSBA1ClientActor(
            socketFactory: { radio1.nextSocketSync() },
            restoreStore: store,
            timing: makeTiming()
        )
        try await client1.connect(config: config)

        let journalWhileConnected = try store.load()
        #expect(journalWhileConnected["IC-7300MK2@192.168.1.99:DATA_MOD"] == 2)
        #expect(journalWhileConnected["IC-7300MK2@192.168.1.99:DATA_OFF_MOD"] == 3)
        #expect(await radio1.dataModValue == 5)
        #expect(await radio1.voiceModValue == 5)

        // Low-power tune temporarily changes to AM / power 38, streams 1 kHz tone, and restores originals + clears TUNE_* journal.
        try await client1.runTune(.lowPower)
        #expect(await radio1.modeCode == RadioMode.usb.civCode)
        #expect(await radio1.rfPowerRaw == 128)
        #expect((await radio1.capturedAudioPackets).count >= 2)
        let journalAfterTune = try store.load()
        #expect(journalAfterTune["IC-7300MK2@192.168.1.99:TUNE_MODE"] == nil)
        #expect(journalAfterTune["IC-7300MK2@192.168.1.99:TUNE_POWER"] == nil)

        // Clean disconnect restores modulation originals (never MIC alone), sends 0xC0 close, 0x40 magic=0x01, and 0x05 disconnects.
        await client1.disconnect()

        #expect(await radio1.dataModValue == 2)
        #expect(await radio1.voiceModValue == 3)
        #expect((try store.load()).isEmpty)
        #expect(await radio1.capturedCIVOpenClose.contains { $0.isClose && $0.magic == 0x00 })
        #expect(await radio1.capturedTokenMagics.contains(RSBA1Constants.tokenRemoveMagic))
        #expect(await radio1.capturedControlDisconnects == 1)
        #expect(await radio1.capturedCIVDisconnects == 1)
        #expect(await radio1.capturedAudioDisconnects == 1)

        // 2. Simulate crash leaving TUNE_* and DATA_MOD/DATA_OFF_MOD on disk, then reconnect & verify recovery!
        try store.update([
            "IC-7300MK2@192.168.1.99:TUNE_MODE": Int(RadioMode.lsb.civCode),
            "IC-7300MK2@192.168.1.99:TUNE_DATA": 1,
            "IC-7300MK2@192.168.1.99:TUNE_FILTER": 2,
            "IC-7300MK2@192.168.1.99:TUNE_POWER": 200,
            "IC-7300MK2@192.168.1.99:DATA_MOD": 1,
            "IC-7300MK2@192.168.1.99:DATA_OFF_MOD": 3
        ])

        let radio2 = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialModeCode: RadioMode.am.civCode,
            initialDataMode: false,
            initialFilter: 1,
            initialPowerRaw: 38,
            initialDataMod: 5,
            initialVoiceMod: 5
        )
        await radio2.installHooks()
        let client2 = RSBA1ClientActor(
            socketFactory: { radio2.nextSocketSync() },
            restoreStore: store,
            timing: makeTiming()
        )
        try await client2.connect(config: config)

        // Crashed TUNE_* settings were restored on connect & cleared from disk.
        #expect(await radio2.modeCode == RadioMode.lsb.civCode)
        #expect(await radio2.dataMode == true)
        #expect(await radio2.filter == 2)
        #expect(await radio2.rfPowerRaw == 200)
        let journalAfterCrashRecovery = try store.load()
        #expect(journalAfterCrashRecovery["IC-7300MK2@192.168.1.99:TUNE_MODE"] == nil)
        #expect(journalAfterCrashRecovery["IC-7300MK2@192.168.1.99:DATA_MOD"] == 1)
        #expect(journalAfterCrashRecovery["IC-7300MK2@192.168.1.99:DATA_OFF_MOD"] == 3)

        // Disconnect now restores the original DATA_MOD=1 & DATA_OFF_MOD=3 from the crash journal!
        await client2.disconnect()
        #expect(await radio2.dataModValue == 1)
        #expect(await radio2.voiceModValue == 3)
        #expect((try store.load()).isEmpty)
    }

    // MARK: - Controls, RX Audio & Inbound Mode Change Auto-Disarm

    @Test("Controls update radio state, RX audio yields PCM frames, and inbound CW mode auto-disarms active PTT")
    func controlsRxAudioAndInboundModeAutoDisarm() async throws {
        let radio = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))

        try await client.setFrequencyHz(14_074_000)
        #expect(await radio.frequencyHz == 14_074_000)

        try await client.setOperatingMode(.am, dataMode: false, filter: 2)
        #expect(await radio.modeCode == RadioMode.am.civCode)
        #expect(await radio.filter == 2)

        try await client.setRFPowerPercent(50)
        #expect(await radio.rfPowerRaw == 128)

        // Inject RX audio frame from radio and verify rxAudioFrames delivery.
        let rxPCM = Data((0..<1364).map { UInt8($0 & 0xFF) })
        await radio.injectRXAudio(rxPCM)
        var receivedPCM: Data?
        for await frame in client.rxAudioFrames {
            receivedPCM = frame
            break
        }
        #expect(receivedPCM == rxPCM)

        // Arm & key PTT, then simulate radio changing mode to CW (0x03) via transceive CI-V frame.
        try await client.setPTTArmed(true)
        try await client.startPTT()
        #expect(await radio.isTransmitting == true)

        await radio.injectCIVTransceive([0x01, 0x03, 0x01])

        var sawAutoStopped = false
        for await event in client.events {
            if case .pttAutoStopped = event {
                sawAutoStopped = true
                break
            }
        }
        #expect(sawAutoStopped)
        #expect(await radio.isTransmitting == false)

        await client.disconnect()
    }

    @Test("13. Pre-connect modulation preference and 4-byte 1A 06 DATA mode + filter writes")
    func preConnectModulationPreferenceAndDataModeWrites() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialDataMod: 1,
            initialVoiceMod: 0
        )
        await radio.installHooks()

        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        // Disable DATA MOD management before connecting; VOICE MOD remains managed.
        try await client.setModulationManagement(.data, enabled: false)
        try await client.connect(config: makeConfig(profile: .ic7300mk2))

        #expect(await radio.dataModValue == 1)
        #expect(await radio.voiceModValue == RadioProfile.ic7300mk2.lanModValue)
        let connectedState = await client.currentState()
        #expect(connectedState.managesDataMod == false)
        #expect(connectedState.managesVoiceMod == true)
        #expect(connectedState.modRestorePending == true)

        // Switching into LSB-D with FIL2 must send 4-byte [0x1A, 0x06, 0x01, 0x02].
        try await client.setOperatingMode(.lsb, dataMode: true, filter: 2)
        #expect(await radio.modeCode == RadioMode.lsb.civCode)
        #expect(await radio.dataMode == true)
        #expect(await radio.filter == 2)
        let stateAfterDataOn = await client.currentState()
        #expect(stateAfterDataOn.mode == .lsb)
        #expect(stateAfterDataOn.dataMode == true)
        #expect(stateAfterDataOn.filter == 2)

        let commandsAfterOn = await radio.capturedCIVCommands
        #expect(commandsAfterOn.contains([0x1A, 0x06, 0x01, 0x02]))

        // Turning DATA mode off must send 4-byte [0x1A, 0x06, 0x00, 0x00].
        try await client.setOperatingMode(.lsb, dataMode: false, filter: 1)
        #expect(await radio.dataMode == false)
        let commandsAfterOff = await radio.capturedCIVCommands
        #expect(commandsAfterOff.contains([0x1A, 0x06, 0x00, 0x00]))

        await client.disconnect()
        #expect(await radio.voiceModValue == RadioProfile.ic7300mk2.micUSBModValue)
        #expect(await radio.dataModValue == 1)
    }

    @Test("14. Reads and writes Preamp (16 02), Noise Blanker (16 22), and Noise Reduction (16 40), and guards IC-705 VHF P.AMP 2")
    func frontEndPreampNoiseBlankerAndNoiseReduction() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "X-IC-705",
            advertisedCIVAddress: 0xA4,
            initialPreamp: PreampMode.preamp1.rawValue,
            initialNoiseBlanker: true,
            initialNoiseReduction: false
        )
        await radio.installHooks()

        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic705))

        let initial = await client.currentState()
        #expect(initial.preamp == .preamp1)
        #expect(initial.noiseBlankerEnabled == true)
        #expect(initial.noiseReductionEnabled == false)

        // HF (7.074 MHz) supports P.AMP 2 on IC-705
        try await client.setPreamp(.preamp2)
        #expect(await radio.preampRaw == 0x02)
        #expect((await client.currentState()).preamp == .preamp2)

        try await client.setNoiseBlanker(false)
        #expect(await radio.noiseBlanker == false)
        #expect((await client.currentState()).noiseBlankerEnabled == false)

        try await client.setNoiseReduction(true)
        #expect(await radio.noiseReduction == true)
        #expect((await client.currentState()).noiseReductionEnabled == true)

        // Move to 2m (144.200 MHz): IC-705 only supports OFF / P.AMP 1 on VHF/UHF
        try await client.setFrequencyHz(144_200_000)
        try await client.setPreamp(.preamp1)
        #expect((await client.currentState()).preamp == .preamp1)

        await #expect(throws: RadioClientError.self) {
            try await client.setPreamp(.preamp2)
        }

        await client.disconnect()
    }

    @Test("15. DSP levels, ATT, ANF, COMP, RF Gain, OVF, Split/Duplex/CTCSS, and Wake/Standby power with mod restore")
    func dspLevelsAttSplitToneAndRemotePower() async throws {
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialDataMod: 1,
            initialVoiceMod: 2,
            startsPoweredOff: true
        )
        await radio.installHooks()

        let store = makeTempStore()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: store,
            timing: makeTiming()
        )

        // Wake from LAN standby (sends 18 01 before initial state queries)
        try await client.wakeAndConnect(config: makeConfig(profile: .ic7300mk2))
        #expect(await radio.isPoweredOn == true)

        try await client.setAttenuator(true)
        #expect(await radio.attenuatorByte == 0x20)
        #expect((await client.currentState()).attenuatorEnabled == true)

        try await client.setAutoNotch(true)
        try await client.setCompressor(true)
        #expect(await radio.autoNotch == true)
        #expect(await radio.compressor == true)

        try await client.setRFGainPercent(80)
        try await client.setNoiseBlankerLevelPercent(40)
        try await client.setNoiseReductionLevelPercent(60)
        let afterLevels = await client.currentState()
        #expect(afterLevels.rfGainPercent == 80)
        #expect(afterLevels.noiseBlankerLevelPercent == 40)
        #expect(afterLevels.noiseReductionLevelPercent == 60)

        // OVF transceive frame updates ovfDetected
        await radio.injectCIVTransceive([0x1A, 0x09, 0x01])
        try await Task.sleep(for: .milliseconds(25))
        #expect((await client.currentState()).ovfDetected == true)

        // VFO B, DUP- offset, and TSQL 127.3 Hz
        try await client.selectVFO(.vfoB)
        try await client.setSplitDuplex(.dupMinus)
        try await client.setRepeaterToneMode(.tsql)
        try await client.setRepeaterToneTenthsHz(1273)
        let repeaterState = await client.currentState()
        #expect(repeaterState.activeVFO == .vfoB)
        #expect(repeaterState.splitDuplexMode == .dupMinus)
        #expect(repeaterState.repeaterToneMode == .tsql)
        #expect(repeaterState.repeaterToneTenthsHz == 1273)
        #expect(repeaterState.vfoSummaryBadge == "DUP− 127.3")

        // Turning off DUP- sends 0F 10 (duplex off)
        try await client.setSplitDuplex(.off)
        let cmds = await radio.capturedCIVCommands
        #expect(cmds.contains([0x0F, 0x10]))

        // Standby power-off restores DATA_MOD=1 and DATA_OFF_MOD=2 BEFORE sending 18 00!
        try await client.powerOffAndDisconnect()
        #expect(await radio.isPoweredOn == false)
        #expect(await radio.dataModValue == 1)
        #expect(await radio.voiceModValue == 2)
        #expect((try store.load()).isEmpty)
    }

    @Test("16. CI-V watchdog self-heals via rehandshake when radio drops CI-V UDP session and resets sequence")
    func civWatchdogSelfHealsAfterStreamDrop() async throws {
        let radio = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio.installHooks()

        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming(civWatchdogInterval: .milliseconds(35))
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))

        // Simulate radio timing out civStream during an iOS notification/network pause
        // so 0xC0 alone is ignored until 0x03 -> 0x04 -> 0x06 rehandshake runs and resets civSeq to 1.
        await radio.simulateCIVSessionDrop()

        var sawWatchdogStart = false
        var sawRecovered = false
        for await event in client.events {
            if case .log(let msg) = event {
                if msg.contains("CI-V watchdog: requesting data start") {
                    sawWatchdogStart = true
                }
                if msg.contains("CI-V stream recovered.") {
                    sawRecovered = true
                    break
                }
            }
        }
        #expect(sawWatchdogStart == true)
        #expect(sawRecovered == true)

        // Verify CI-V commands work normally immediately after self-healing without reconnecting!
        try await client.setFrequencyHz(21_300_000)
        #expect(await radio.frequencyHz == 21_300_000)

        await client.disconnect()
    }

    @Test("17. Radio already on LAN or MIC resets to MIC+USB on disconnect and honors custom restore targets")
    func modRestoreAlwaysResetsToMicUSBOrConfiguredTarget() async throws {
        // Case A: Radio starts with DATA MOD=LAN (5) and DATA OFF MOD=MIC (0)
        let radio = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialDataMod: 5,
            initialVoiceMod: 0
        )
        await radio.installHooks()

        let store = makeTempStore()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: store,
            timing: makeTiming()
        )

        try await client.connect(config: makeConfig(profile: .ic7300mk2))
        #expect(await radio.dataModValue == 5)
        #expect(await radio.voiceModValue == 5)

        await client.disconnect()
        #expect(await radio.dataModValue == RadioProfile.ic7300mk2.micUSBModValue)
        #expect(await radio.voiceModValue == RadioProfile.ic7300mk2.micUSBModValue)
        #expect((try store.load()).isEmpty)

        // Case B: Custom restore targets (DATA MOD -> USB (1), DATA OFF MOD -> MIC+ACC (4))
        let radio2 = SimulatedRSBA1Radio(
            advertisedName: "IC-7300MK2",
            advertisedCIVAddress: 0xB6,
            initialDataMod: 3,
            initialVoiceMod: 3
        )
        await radio2.installHooks()

        let client2 = RSBA1ClientActor(
            socketFactory: { radio2.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )
        await client2.setModulationRestoreTarget(.data, source: 1)
        await client2.setModulationRestoreTarget(.voice, source: 4)
        try await client2.connect(config: makeConfig(profile: .ic7300mk2))
        #expect(await radio2.dataModValue == 5)
        #expect(await radio2.voiceModValue == 5)

        await client2.disconnect()
        #expect(await radio2.dataModValue == 1)
        #expect(await radio2.voiceModValue == 4)
    }

    @Test("18. CW works on both radios, WFM is IC-705 only, and both lock voice PTT")
    func cwAndWfmSupportByProfile() async throws {
        // IC-7300MK2: CW allowed, WFM rejected
        let radio7300 = SimulatedRSBA1Radio(advertisedName: "IC-7300MK2", advertisedCIVAddress: 0xB6)
        await radio7300.installHooks()
        let client7300 = RSBA1ClientActor(
            socketFactory: { radio7300.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )
        try await client7300.connect(config: makeConfig(profile: .ic7300mk2))

        try await client7300.setOperatingMode(.cw, dataMode: true, filter: 2)
        #expect(await radio7300.modeCode == RadioMode.cw.civCode)
        #expect(await radio7300.filter == 2)
        #expect(await radio7300.dataMode == false)

        await #expect(throws: RadioClientError.self) {
            try await client7300.setPTTArmed(true)
        }
        await #expect(throws: RadioClientError.self) {
            try await client7300.setOperatingMode(.wfm, dataMode: false, filter: 1)
        }
        await client7300.disconnect()

        // IC-705: both CW and WFM allowed, both lock voice PTT
        let radio705 = SimulatedRSBA1Radio(
            advertisedName: "IC-705",
            advertisedCIVAddress: 0xA4,
            initialDataMod: 3,
            initialVoiceMod: 3
        )
        await radio705.installHooks()
        let client705 = RSBA1ClientActor(
            socketFactory: { radio705.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )
        try await client705.connect(config: makeConfig(profile: .ic705))

        try await client705.setOperatingMode(.wfm, dataMode: false, filter: 1)
        #expect(await radio705.modeCode == RadioMode.wfm.civCode)
        await #expect(throws: RadioClientError.self) {
            try await client705.setPTTArmed(true)
        }

        try await client705.setOperatingMode(.cw, dataMode: false, filter: 3)
        #expect(await radio705.modeCode == RadioMode.cw.civCode)
        #expect(await radio705.filter == 3)
        await client705.disconnect()
    }

    @Test("disconnectForTermination immediately sends unkey, CI-V close, token remove, and UDP disconnects")
    func disconnectForTerminationSendsAllTeardownPackets() async throws {
        let radio = SimulatedRSBA1Radio(dropUnkeyReplies: true)
        await radio.installHooks()
        let client = RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: makeTempStore(),
            timing: makeTiming()
        )
        try await client.connect(config: makeConfig())
        try await client.setPTTArmed(true)
        try await client.startPTT()

        // Even when CI-V replies are dropped, disconnectForTermination must not stall and must
        // immediately emit unkey, CI-V close, token remove, and disconnect packets on all 3 streams.
        await client.disconnectForTermination()

        let civCommands = await radio.capturedCIVCommands
        #expect(civCommands.contains([0x1C, 0x00, 0x00]))
        let civOpenClose = await radio.capturedCIVOpenClose
        #expect(civOpenClose.contains { $0.isClose })
        let tokenMagics = await radio.capturedTokenMagics
        #expect(tokenMagics.contains(RSBA1Constants.tokenRemoveMagic))
        #expect(await radio.capturedAudioDisconnects >= 1)
        #expect(await radio.capturedCIVDisconnects >= 1)
        #expect(await radio.capturedControlDisconnects >= 1)
    }
}

// MARK: - Transmit safety & link loss

extension RSBA1ClientTests {
    private func makeClient(
        _ radio: SimulatedRSBA1Radio,
        timing: RSBA1TimingConfig,
        store: RestoreStore? = nil
    ) async -> RSBA1ClientActor {
        await radio.installHooks()
        return RSBA1ClientActor(
            socketFactory: { radio.nextSocketSync() },
            restoreStore: store ?? makeTempStore(),
            timing: timing
        )
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("Releasing or disarming PTT before key-down is confirmed never leaves the radio keyed", arguments: [true, false])
    func releaseDuringKeyDown(release: Bool) async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming(civRetryInterval: .milliseconds(500)))
        try await client.connect(config: makeConfig())
        try await client.setPTTArmed(true)
        await radio.setKeyDownReplyDelay(.milliseconds(120))

        let start = Task { try await client.startPTT() }
        #expect(await eventually { await radio.isTransmitting })
        if release {
            await client.stopPTT(reason: "Released", forceRadioUnkey: false)
        } else {
            try await client.setPTTArmed(false)
        }
        await #expect(throws: RadioClientError.cancelled) { try await start.value }

        #expect(await radio.isTransmitting == false)
        #expect(await client.currentState().isTransmitting == false)
        #expect(await client.currentState().phase == .ready)

        // The next press works normally.
        await radio.setKeyDownReplyDelay(.zero)
        try await client.setPTTArmed(true)
        try await client.startPTT()
        #expect(await radio.isTransmitting)
        await client.disconnect()
        #expect(await radio.isTransmitting == false)
    }

    @Test("A lost key-down reply unkeys the radio")
    func lostKeyDownReplyUnkeys() async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming())
        try await client.connect(config: makeConfig())
        try await client.setPTTArmed(true)
        await radio.setDropKeyDownReplies(true)

        await #expect(throws: RadioClientError.self) { try await client.startPTT() }
        #expect(await radio.isTransmitting == false)
        #expect(await client.currentState().transmitUncertain == false)
        await client.disconnect()
    }

    @Test("An uncertain transmitter is released and cleared by polling once the radio answers")
    func uncertainTransmitRecovers() async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming(statusPollInterval: .milliseconds(30), txMeterPollInterval: .milliseconds(30)))
        try await client.connect(config: makeConfig())
        try await client.setPTTArmed(true)
        try await client.startPTT()
        await radio.setOffline(true)
        await client.stopPTT(reason: "Released", forceRadioUnkey: false)
        #expect(await client.currentState().transmitUncertain)
        #expect(await radio.isTransmitting)

        await radio.setOffline(false)
        #expect(await eventually { await client.currentState().transmitUncertain == false })
        #expect(await radio.isTransmitting == false)
        await client.disconnect()
    }

    @Test("Low-power tune keeps its journal when the link drops, then restores it")
    func tuneJournalSurvivesLinkLoss() async throws {
        let radio = SimulatedRSBA1Radio(initialPowerRaw: 200)
        let store = makeTempStore()
        let client = await makeClient(
            radio,
            timing: makeTiming(statusPollInterval: .milliseconds(30), txMeterPollInterval: .milliseconds(30), toneTuneDuration: .milliseconds(400)),
            store: store
        )
        try await client.connect(config: makeConfig())
        let tune = Task { try await client.runTune(.lowPower) }
        #expect(await eventually { await client.currentState().isTransmitting })
        await radio.setOffline(true)
        _ = try? await tune.value

        #expect(await client.currentState().tuneRestorePending)
        #expect(await client.currentState().transmitUncertain)
        #expect(try store.load().keys.contains { $0.hasSuffix("TUNE_POWER") })
        #expect(await radio.rfPowerRaw == 38)

        await radio.setOffline(false)
        #expect(await eventually { await client.currentState().tuneRestorePending == false })
        #expect(await radio.rfPowerRaw == 200)
        #expect(await radio.modeCode == RadioMode.usb.civCode)
        #expect(await radio.isTransmitting == false)
        #expect(try !store.load().keys.contains { $0.contains("TUNE_") })
        await client.disconnect()
    }

    @Test("A silent radio ends the session with linkLost")
    func silentRadioIsDeclaredLost() async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(
            radio,
            timing: makeTiming(statusPollInterval: .milliseconds(20), linkLossTimeout: .milliseconds(200))
        )
        try await client.connect(config: makeConfig())
        // Traffic keeps it alive well past the timeout.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await client.currentState().phase == .ready)

        await radio.setOffline(true)
        var sawLinkLost = false
        for await event in client.events {
            if case .linkLost = event { sawLinkLost = true; break }
        }
        #expect(sawLinkLost)
        #expect(await client.currentState().phase == .disconnected)
    }

    @Test("Connecting to a radio left transmitting by a dead session unkeys it and stays disarmed")
    func reconnectUnkeys() async throws {
        // The mock serves one session, so a second one stands in for the same radio, still keyed.
        let before = SimulatedRSBA1Radio()
        let after = SimulatedRSBA1Radio()
        await before.installHooks()
        await after.installHooks()
        await after.setTransmitting(true)
        let sockets = SocketQueue()
        for radio in [before, after] {
            sockets.enqueue((0..<3).map { _ in radio.nextSocketSync() })
        }
        let client = RSBA1ClientActor(
            socketFactory: { sockets.dequeue() },
            restoreStore: makeTempStore(),
            timing: makeTiming(linkLossTimeout: .milliseconds(200))
        )
        try await client.connect(config: makeConfig())
        try await client.setPTTArmed(true)
        try await client.startPTT()
        await before.setOffline(true)
        #expect(await eventually { await client.currentState().phase == .disconnected })

        try await client.connect(config: makeConfig())
        #expect(await after.isTransmitting == false)
        #expect(await client.currentState().phase == .ready)
        #expect(await client.currentState().isPTTArmed == false)
        await client.disconnect()
    }

    @Test("A silent link is dropped sooner while transmitting than while receiving", arguments: [true, false])
    func transmitLinkLossIsFaster(transmitting: Bool) async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming(transmitLinkLossTimeout: .milliseconds(200)))
        try await client.connect(config: makeConfig())
        if transmitting {
            try await client.setPTTArmed(true)
            try await client.startPTT()
        }
        await radio.setOffline(true)
        if transmitting {
            #expect(await eventually { await client.currentState().phase == .disconnected })
        } else {
            try await Task.sleep(for: .seconds(1))
            #expect(await client.currentState().phase == .ready)
        }
        await client.disconnect()
    }

    @Test("Cancelling a connect leaves the client disconnected, not failed")
    func cancelledConnectIsClean() async throws {
        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming())
        await radio.setOffline(true)
        let connect = Task { try await client.connect(config: makeConfig()) }
        try await Task.sleep(for: .milliseconds(30))
        await client.disconnect()
        await #expect(throws: RadioClientError.cancelled) { try await connect.value }
        #expect(await client.currentState().phase == .disconnected)
    }

    @Test("IF filter width follows the radio, mode and filter")
    func filterWidth() async throws {
        var state = RadioState()
        #expect(state.filterWidthText == nil)
        state.filterWidthIndex = 9
        #expect(state.filterWidthText == "500 Hz")
        state.filterWidthIndex = 28
        #expect(state.filterWidthText == "2.4 kHz")
        state.filterWidthIndex = 40
        #expect(state.filterWidthText == "3.6 kHz")
        state.mode = .am
        state.filterWidthIndex = 44
        #expect(state.filterWidthText == "9 kHz")
        state.mode = .fm
        state.filter = 3
        #expect(state.filterWidthText == "7 kHz")
        state.mode = .wfm
        #expect(state.filterWidthText == nil)

        let radio = SimulatedRSBA1Radio()
        let client = await makeClient(radio, timing: makeTiming())
        try await client.connect(config: makeConfig())
        #expect(await client.currentState().filterWidthHz == 2_400)

        await radio.setFilterWidthBCD(0x09)
        try await client.setOperatingMode(.cw, dataMode: false, filter: 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await client.currentState().filterWidthHz == 500)

        // FM widths are fixed, and asking for one would be rejected.
        try await client.setOperatingMode(.fm, dataMode: false, filter: 1)
        let sent = await radio.capturedCIVCommands.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.currentState().filterWidthHz == 15_000)
        #expect(await !radio.capturedCIVCommands.dropFirst(sent).contains([0x1A, 0x03]))
        await client.disconnect()
    }

    @Test("Tuning is limited to published receive coverage")
    func receiveCoverage() async throws {
        let ic705 = RadioProfile.ic705
        #expect(ic705.canReceive(199_999_999))
        #expect(!ic705.canReceive(200_000_000))
        #expect(!ic705.canReceive(399_999_999))
        #expect(ic705.canReceive(470_000_000))
        #expect(!RadioProfile.ic7300mk2.canReceive(144_200_000))
        #expect(ic705.receiveRangeText == "0.03–199.999999, 400–470 MHz")
        #expect(ic705.step(199_975_000, by: .khz25, direction: 1) == 400_000_000)
        #expect(ic705.step(400_000_000, by: .khz25, direction: -1) == 199_975_000)
        #expect(ic705.step(470_000_000, by: .khz25, direction: 1) == 470_000_000)

        let radio = SimulatedRSBA1Radio(advertisedName: "IC-705", advertisedCIVAddress: 0xA4)
        let client = await makeClient(radio, timing: makeTiming())
        try await client.connect(config: makeConfig(profile: .ic705))
        await #expect(throws: RadioClientError.self) { try await client.setFrequencyHz(300_000_000) }
        #expect(await radio.frequencyHz == 7_074_000)
        await client.disconnect()
    }

    @Test("A corrupt restore journal is set aside instead of blocking connects")
    func corruptJournal() throws {
        let store = makeTempStore()
        try store.record(1, for: "a")
        try Data("not json".utf8).write(to: store.url)
        #expect(try store.load().isEmpty)
        try store.record(2, for: "b")
        #expect(try store.load() == ["b": 2])
    }
}

// MARK: - Simulated RS-BA1 Radio Harness

private actor SimulatedRSBA1Radio {
    let controlSocket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 0)
    let civSocket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 0)
    let audioSocket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 0)

    private let socketQueue = SocketQueue()

    let advertisedName: String
    let advertisedCIVAddress: UInt8
    let failAuthOnLogin: Bool
    let capabilitiesBeforeTokenAuth: Bool
    let busyBeforeStreamRequestBy: String?
    let grantViaConnInfoNotice: Bool
    let dynamicCIVPort: UInt16
    let dynamicAudioPort: UInt16
    let dropUnkeyReplies: Bool
    var rejectTokenRenewalOnce: Bool

    var frequencyHz: UInt64 = 7_074_000
    var modeCode: UInt8
    var dataMode: Bool
    var filter: UInt8
    var rfPowerRaw: UInt8
    var rfGainRaw: UInt8 = 255
    var nbLevelRaw: UInt8 = 128
    var nrLevelRaw: UInt8 = 128
    var preampRaw: UInt8
    var attenuatorByte: UInt8 = 0x00
    var noiseBlanker: Bool
    var noiseReduction: Bool
    var autoNotch: Bool = false
    var compressor: Bool = false
    var repeaterToneOn: Bool = false
    var repeaterTSQLOn: Bool = false
    var toneTenthsHz: UInt16 = 885
    var splitDuplexByte: UInt8 = 0x00
    var ovfByte: UInt8 = 0x00
    var filterWidthBCD: UInt8 = 0x28
    func setFilterWidthBCD(_ value: UInt8) { filterWidthBCD = value }
    var isPoweredOn: Bool
    var civDroppedUntilRehandshake = false
    private var isOffline = false
    private var dropKeyDownReplies = false
    private var keyDownReplyDelay: Duration = .zero
    var isTransmitting = false
    var tunerState: UInt8 = 0
    var dataModValue: UInt8
    var voiceModValue: UInt8

    private var controlSeq: UInt16 = 1
    private var civSeq: UInt16 = 1
    private var initialAuthDone = false
    private var controlLocalSID: UInt32 = 0
    private let controlRemoteSID: UInt32 = 0xCAFE_0001
    private let civRemoteSID: UInt32 = 0xCAFE_0002
    private let audioRemoteSID: UInt32 = 0xCAFE_0003

    private(set) var capturedStreamRequests: [Data] = []
    private(set) var capturedCIVCommands: [[UInt8]] = []
    private(set) var capturedCIVOpenClose: [(isClose: Bool, magic: UInt8)] = []
    private(set) var capturedTokenMagics: [UInt8] = []
    private(set) var capturedAudioPackets: [Data] = []
    private(set) var capturedUntrackedIdleSeqs: [UInt16] = []
    private(set) var capturedControlDisconnects = 0
    private(set) var capturedCIVDisconnects = 0
    private(set) var capturedAudioDisconnects = 0

    init(
        advertisedName: String = "IC-7300MK2",
        advertisedCIVAddress: UInt8 = 0xB6,
        failAuthOnLogin: Bool = false,
        capabilitiesBeforeTokenAuth: Bool = false,
        busyBeforeStreamRequestBy: String? = nil,
        grantViaConnInfoNotice: Bool = false,
        dynamicCIVPort: UInt16 = 50_002,
        dynamicAudioPort: UInt16 = 50_003,
        dropUnkeyReplies: Bool = false,
        rejectTokenRenewalOnce: Bool = false,
        initialModeCode: UInt8 = RadioMode.usb.civCode,
        initialDataMode: Bool = false,
        initialFilter: UInt8 = 1,
        initialPowerRaw: UInt8 = 128,
        initialPreamp: UInt8 = 0,
        initialNoiseBlanker: Bool = false,
        initialNoiseReduction: Bool = false,
        initialDataMod: UInt8 = 0,
        initialVoiceMod: UInt8 = 0,
        startsPoweredOff: Bool = false
    ) {
        self.advertisedName = advertisedName
        self.advertisedCIVAddress = advertisedCIVAddress
        self.failAuthOnLogin = failAuthOnLogin
        self.capabilitiesBeforeTokenAuth = capabilitiesBeforeTokenAuth
        self.busyBeforeStreamRequestBy = busyBeforeStreamRequestBy
        self.grantViaConnInfoNotice = grantViaConnInfoNotice
        self.dynamicCIVPort = dynamicCIVPort
        self.dynamicAudioPort = dynamicAudioPort
        self.dropUnkeyReplies = dropUnkeyReplies
        self.rejectTokenRenewalOnce = rejectTokenRenewalOnce
        self.modeCode = initialModeCode
        self.dataMode = initialDataMode
        self.filter = initialFilter
        self.rfPowerRaw = initialPowerRaw
        self.preampRaw = initialPreamp
        self.noiseBlanker = initialNoiseBlanker
        self.noiseReduction = initialNoiseReduction
        self.dataModValue = initialDataMod
        self.voiceModValue = initialVoiceMod
        self.isPoweredOn = !startsPoweredOff
        self.socketQueue.enqueue([controlSocket, civSocket, audioSocket])
    }

    nonisolated func nextSocketSync() -> any UDPDatagramSocket {
        socketQueue.dequeue()
    }

    func setTransmitting(_ transmitting: Bool) { isTransmitting = transmitting }
    func setOffline(_ offline: Bool) { isOffline = offline }
    func setDropKeyDownReplies(_ drop: Bool) { dropKeyDownReplies = drop }
    func setKeyDownReplyDelay(_ delay: Duration) { keyDownReplyDelay = delay }

    func simulateCIVSessionDrop() {
        civDroppedUntilRehandshake = true
        civSeq = 1
    }

    func installHooks() async {
        await controlSocket.setOnSend { [weak self] pkt in
            await self?.handleControlSend(pkt)
        }
        await civSocket.setOnSend { [weak self] pkt in
            await self?.handleCIVSend(pkt)
        }
        await audioSocket.setOnSend { [weak self] pkt in
            await self?.handleAudioSend(pkt)
        }
    }

    func injectRXAudio(_ pcm: Data) async {
        let pkt = RSBA1Packet.audioFrame(
            senderID: audioRemoteSID,
            receiverID: 0,
            sendAudioSeq: 1,
            pcmPayload: pcm
        )
        await audioSocket.injectIncoming(pkt)
    }

    func injectCIVTransceive(_ payload: [UInt8]) async {
        let encoded = CIVCodec.encode(command: payload, radioAddress: 0x00, controllerAddress: advertisedCIVAddress)
        let seq = nextCIVSeq()
        var pkt = RSBA1Packet.civData(
            senderID: civRemoteSID,
            receiverID: 0,
            sendSeq: seq,
            payload: encoded
        )
        pkt.writeU16LE(seq, at: 6)
        await civSocket.injectIncoming(pkt)
    }

    private func handleControlSend(_ pkt: Data) async {
        guard !isOffline else { return }
        guard pkt.count >= RSBA1Constants.controlSize else { return }
        let type = pkt.readU16LE(at: 4)
        let clientSID = pkt.readU32BE(at: 8)
        controlLocalSID = clientSID

        if type == RSBA1Constants.pktTypeAreYouThere {
            await controlSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeIAmHere, seq: 0, sent: controlRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeAreYouReady {
            await controlSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeAreYouReady, seq: 1, sent: controlRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeDisconnect {
            capturedControlDisconnects += 1
            return
        }
        guard type == RSBA1Constants.pktTypeData else { return }

        if pkt.count == RSBA1Constants.controlSize {
            let seq = pkt.readU16LE(at: 6)
            capturedUntrackedIdleSeqs.append(seq)
            return
        }

        if pkt.count == RSBA1Constants.loginSize {
            let reqTok = pkt.readU16LE(at: 0x1A)
            let err: UInt32 = failAuthOnLogin ? 0xFEFF_FFFF : 0
            let resp = makeLoginResponse(senderID: controlRemoteSID, receiverID: clientSID, tokRequest: reqTok, token: 0xDEAD_BEEF, errorCode: err)
            await controlSocket.injectIncoming(resp)
            return
        }

        if pkt.count == RSBA1Constants.tokenSize {
            let magic = pkt[0x15]
            capturedTokenMagics.append(magic)
            guard magic == RSBA1Constants.tokenRenewMagic else { return }
            let reqTok = pkt.readU16LE(at: 0x1A)
            let tok = pkt.readU32LE(at: 0x1C)

            if !initialAuthDone {
                initialAuthDone = true
                if let busyComputer = busyBeforeStreamRequestBy {
                    let busyNotice = makeConnInfoNotice(
                        senderID: controlRemoteSID,
                        receiverID: clientSID,
                        seq: 0x0042,
                        tokRequest: reqTok,
                        token: tok,
                        isBusy: true,
                        computerName: busyComputer
                    )
                    await controlSocket.injectIncoming(busyNotice)
                    return
                }
                let tokenResp = makeTokenResponse(senderID: controlRemoteSID, receiverID: clientSID, magic: magic, tokRequest: reqTok, token: tok, responseCode: 0)
                let caps = makeCapabilities(senderID: controlRemoteSID, receiverID: clientSID)
                if capabilitiesBeforeTokenAuth {
                    await controlSocket.injectIncoming(caps)
                    await controlSocket.injectIncoming(tokenResp)
                } else {
                    await controlSocket.injectIncoming(tokenResp)
                    await controlSocket.injectIncoming(caps)
                }
            } else if rejectTokenRenewalOnce {
                rejectTokenRenewalOnce = false
                let rejected = makeTokenResponse(
                    senderID: controlRemoteSID,
                    receiverID: clientSID,
                    magic: magic,
                    tokRequest: 0x7788,
                    token: 0xCAFE_4321,
                    responseCode: 0xFFFF_FFFF
                )
                await controlSocket.injectIncoming(rejected)
            } else {
                let ok = makeTokenResponse(senderID: controlRemoteSID, receiverID: clientSID, magic: magic, tokRequest: reqTok, token: tok, responseCode: 0)
                await controlSocket.injectIncoming(ok)
            }
            return
        }

        if pkt.count == RSBA1Constants.connInfoSize && pkt[0x15] == RSBA1Constants.streamRequestMagic {
            capturedStreamRequests.append(pkt)
            let reqTok = pkt.readU16LE(at: 0x1A)

            if grantViaConnInfoNotice {
                let notice = makeConnInfoNotice(
                    senderID: 0xCAFE_9902,
                    receiverID: 0xBEEF_9901,
                    seq: nextControlSeq(),
                    tokRequest: reqTok &+ 1,
                    token: 0x9988_7766,
                    isBusy: true,
                    computerName: pkt.readNullTerminatedASCII(in: 0x64..<0x74)
                )
                await controlSocket.injectIncoming(notice)
            } else {
                let status = makeStreamStatus(
                    senderID: controlRemoteSID,
                    receiverID: clientSID,
                    civPort: dynamicCIVPort,
                    audioPort: dynamicAudioPort
                )
                await controlSocket.injectIncoming(status)
            }
        }
    }

    private func handleCIVSend(_ pkt: Data) async {
        guard !isOffline else { return }
        guard pkt.count >= RSBA1Constants.controlSize else { return }
        let type = pkt.readU16LE(at: 4)
        let clientSID = pkt.readU32BE(at: 8)

        if type == RSBA1Constants.pktTypeAreYouThere {
            await civSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeIAmHere, seq: 0, sent: civRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeAreYouReady {
            civDroppedUntilRehandshake = false
            await civSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeAreYouReady, seq: 1, sent: civRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeDisconnect {
            capturedCIVDisconnects += 1
            return
        }
        guard !civDroppedUntilRehandshake else { return }
        guard type == RSBA1Constants.pktTypeData else { return }

        if pkt.count == RSBA1Constants.openCloseSize && pkt[0x10] == 0xC0 {
            let magic = pkt[0x15]
            capturedCIVOpenClose.append((isClose: magic == 0x00, magic: magic))
            return
        }

        if let civBytes = RSBA1Packet.parseCIVData(pkt),
           civBytes.count >= 6,
           civBytes[0] == 0xFE, civBytes[1] == 0xFE, civBytes.last == 0xFD
        {
            let cmd = Array(civBytes.dropFirst(4).dropLast())
            capturedCIVCommands.append(cmd)
            let reply = processCIVCommand(cmd)
            if cmd == [0x1C, 0x00, 0x01] {
                if dropKeyDownReplies { return }
                if keyDownReplyDelay > .zero { try? await Task.sleep(for: keyDownReplyDelay) }
            }
            if let replyPayload = reply {
                let encodedReply = CIVCodec.encode(command: replyPayload, radioAddress: 0xE0, controllerAddress: advertisedCIVAddress)
                let seq = nextCIVSeq()
                var replyPkt = RSBA1Packet.civData(
                    senderID: civRemoteSID,
                    receiverID: clientSID,
                    sendSeq: seq,
                    payload: encodedReply
                )
                replyPkt.writeU16LE(seq, at: 6)
                await civSocket.injectIncoming(replyPkt)
            }
        }
    }

    private func handleAudioSend(_ pkt: Data) async {
        guard !isOffline else { return }
        guard pkt.count >= RSBA1Constants.controlSize else { return }
        let type = pkt.readU16LE(at: 4)
        let clientSID = pkt.readU32BE(at: 8)

        if type == RSBA1Constants.pktTypeAreYouThere {
            await audioSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeIAmHere, seq: 0, sent: audioRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeAreYouReady {
            await audioSocket.injectIncoming(makeControl(type: RSBA1Constants.pktTypeAreYouReady, seq: 1, sent: audioRemoteSID, rcvd: clientSID))
            return
        }
        if type == RSBA1Constants.pktTypeDisconnect {
            capturedAudioDisconnects += 1
            return
        }
        if type == RSBA1Constants.pktTypeData && pkt.count > RSBA1Constants.audioHeaderSize {
            capturedAudioPackets.append(pkt)
        }
    }

    private func processCIVCommand(_ cmd: [UInt8]) -> [UInt8]? {
        guard !cmd.isEmpty else { return nil }
        if cmd[0] == 0x18, cmd.count >= 2 {
            isPoweredOn = cmd[1] != 0
            return [0xFB]
        }
        guard isPoweredOn else {
            return nil
        }
        switch cmd[0] {
        case 0x03:
            return [0x03] + CIVCodec.encodeFrequencyHz(frequencyHz)
        case 0x05 where cmd.count >= 6:
            if let hz = CIVCodec.decodeFrequencyHz(Data(cmd.dropFirst().prefix(5))) {
                frequencyHz = hz
            }
            return [0xFB]
        case 0x04:
            return [0x04, modeCode, filter]
        case 0x06 where cmd.count >= 2:
            modeCode = cmd[1]
            if cmd.count >= 3 { filter = cmd[2] }
            return [0xFB]
        case 0x07 where cmd.count >= 2:
            return [0xFB]
        case 0x0F where cmd.count == 1:
            return [0x0F, splitDuplexByte]
        case 0x0F where cmd.count >= 2:
            splitDuplexByte = (cmd[1] == 0x10) ? 0x00 : cmd[1]
            return [0xFB]
        case 0x11 where cmd.count == 1:
            return [0x11, attenuatorByte]
        case 0x11 where cmd.count >= 2:
            attenuatorByte = cmd[1]
            return [0xFB]
        case 0x1A where cmd.count == 2 && cmd[1] == 0x03:
            // Fixed-width modes reject the query.
            return modeCode == 0x05 || modeCode == 0x06 ? [0xFA] : [0x1A, 0x03, filterWidthBCD]
        case 0x1A where cmd.count == 2 && cmd[1] == 0x09:
            return [0x1A, 0x09, ovfByte]
        case 0x1B where cmd.count == 2 && (cmd[1] == 0x00 || cmd[1] == 0x01):
            return [0x1B, cmd[1]] + CIVCodec.encodeCTCSSTenths(toneTenthsHz)
        case 0x1B where cmd.count >= 5 && (cmd[1] == 0x00 || cmd[1] == 0x01):
            if let decoded = CIVCodec.decodeCTCSSTenths(Data(cmd.dropFirst(2).prefix(3))) {
                toneTenthsHz = decoded
            }
            return [0xFB]
        case 0x1A where cmd.count == 2 && cmd[1] == 0x06:
            return [0x1A, 0x06, dataMode ? 0x01 : 0x00, dataMode ? filter : 0x00]
        case 0x1A where cmd.count == 4 && cmd[1] == 0x06:
            dataMode = cmd[2] != 0
            if dataMode && cmd[3] != 0 {
                filter = cmd[3]
            }
            return [0xFB]
        case 0x1A where cmd.count == 3 && cmd[1] == 0x06:
            // Physical Icom transceivers reject 1-byte DATA writes missing the filter byte.
            return [0xFA]
        case 0x1C where cmd.count == 2 && cmd[1] == 0x00:
            return [0x1C, 0x00, isTransmitting ? 0x01 : 0x00]
        case 0x1C where cmd.count >= 3 && cmd[1] == 0x00:
            if cmd[2] == 0x00 && dropUnkeyReplies {
                return nil
            }
            isTransmitting = cmd[2] != 0
            return [0xFB]
        case 0x1C where cmd.count == 2 && cmd[1] == 0x01:
            return [0x1C, 0x01, tunerState]
        case 0x1C where cmd.count >= 3 && cmd[1] == 0x01:
            tunerState = cmd[2] == 0x02 ? 0x00 : cmd[2]
            return [0xFB]
        case 0x14 where cmd.count == 2 && cmd[1] == 0x0A:
            return [0x14, 0x0A] + CIVCodec.encodeLevel0To255(rfPowerRaw)
        case 0x14 where cmd.count >= 4 && cmd[1] == 0x0A:
            if let raw = CIVCodec.decodeLevel0To255(Data(cmd.dropFirst(2).prefix(2))) {
                rfPowerRaw = raw
            }
            return [0xFB]
        case 0x14 where cmd.count == 2 && cmd[1] == 0x02:
            return [0x14, 0x02] + CIVCodec.encodeLevel0To255(rfGainRaw)
        case 0x14 where cmd.count >= 4 && cmd[1] == 0x02:
            if let raw = CIVCodec.decodeLevel0To255(Data(cmd.dropFirst(2).prefix(2))) {
                rfGainRaw = raw
            }
            return [0xFB]
        case 0x14 where cmd.count == 2 && cmd[1] == 0x06:
            return [0x14, 0x06] + CIVCodec.encodeLevel0To255(nrLevelRaw)
        case 0x14 where cmd.count >= 4 && cmd[1] == 0x06:
            if let raw = CIVCodec.decodeLevel0To255(Data(cmd.dropFirst(2).prefix(2))) {
                nrLevelRaw = raw
            }
            return [0xFB]
        case 0x14 where cmd.count == 2 && cmd[1] == 0x12:
            return [0x14, 0x12] + CIVCodec.encodeLevel0To255(nbLevelRaw)
        case 0x14 where cmd.count >= 4 && cmd[1] == 0x12:
            if let raw = CIVCodec.decodeLevel0To255(Data(cmd.dropFirst(2).prefix(2))) {
                nbLevelRaw = raw
            }
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x02:
            return [0x16, 0x02, preampRaw]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x02:
            preampRaw = cmd[2]
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x22:
            return [0x16, 0x22, noiseBlanker ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x22:
            noiseBlanker = cmd[2] != 0
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x40:
            return [0x16, 0x40, noiseReduction ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x40:
            noiseReduction = cmd[2] != 0
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x41:
            return [0x16, 0x41, autoNotch ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x41:
            autoNotch = cmd[2] != 0
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x42:
            return [0x16, 0x42, repeaterToneOn ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x42:
            repeaterToneOn = cmd[2] != 0
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x43:
            return [0x16, 0x43, repeaterTSQLOn ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x43:
            repeaterTSQLOn = cmd[2] != 0
            return [0xFB]
        case 0x16 where cmd.count == 2 && cmd[1] == 0x44:
            return [0x16, 0x44, compressor ? 0x01 : 0x00]
        case 0x16 where cmd.count >= 3 && cmd[1] == 0x44:
            compressor = cmd[2] != 0
            return [0xFB]
        case 0x1A where cmd.count == 4 && cmd[1] == 0x05:
            let item = (UInt16(cmd[2]) << 8) | UInt16(cmd[3])
            let val: UInt8
            if item == RadioProfile.ic7300mk2.dataModMenuItem || item == RadioProfile.ic705.dataModMenuItem {
                val = dataModValue
            } else {
                val = voiceModValue
            }
            return [0x1A, 0x05, cmd[2], cmd[3], CIVCodec.bcdByte(Int(val))]
        case 0x1A where cmd.count >= 5 && cmd[1] == 0x05:
            let item = (UInt16(cmd[2]) << 8) | UInt16(cmd[3])
            if let decoded = CIVCodec.decodeBCDByte(cmd[4]) {
                if item == RadioProfile.ic7300mk2.dataModMenuItem || item == RadioProfile.ic705.dataModMenuItem {
                    dataModValue = UInt8(decoded)
                } else {
                    voiceModValue = UInt8(decoded)
                }
            }
            return [0xFB]
        default:
            return [0xFB]
        }
    }

    private func nextControlSeq() -> UInt16 {
        defer { controlSeq &+= 1 }
        return controlSeq
    }

    private func nextCIVSeq() -> UInt16 {
        defer { civSeq &+= 1 }
        return civSeq
    }

    private func makeControl(type: UInt16, seq: UInt16, sent: UInt32, rcvd: UInt32) -> Data {
        RSBA1Packet.control(type: type, sequence: seq, senderID: sent, receiverID: rcvd)
    }

    private func makeLoginResponse(
        senderID: UInt32,
        receiverID: UInt32,
        tokRequest: UInt16,
        token: UInt32,
        errorCode: UInt32
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.loginResponseSize),
            type: RSBA1Constants.pktTypeData,
            sequence: nextControlSeq(),
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.loginResponseSize)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeU32LE(token, at: 0x1C)
        data.writeU32LE(errorCode, at: 0x30)
        data.writeBytes("FTTH".utf8, at: 0x40)
        return data
    }

    private func makeTokenResponse(
        senderID: UInt32,
        receiverID: UInt32,
        magic: UInt8,
        tokRequest: UInt16,
        token: UInt32,
        responseCode: UInt32
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.tokenSize),
            type: RSBA1Constants.pktTypeData,
            sequence: nextControlSeq(),
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.tokenSize)
        data.writeU8(0x02, at: 0x14)
        data.writeU8(magic, at: 0x15)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeU32LE(token, at: 0x1C)
        data.writeU32LE(responseCode, at: 0x30)
        return data
    }

    private func makeCapabilities(senderID: UInt32, receiverID: UInt32) -> Data {
        let total = RSBA1Constants.capabilitiesHeaderSize + RSBA1Constants.radioCapSize
        var data = RSBA1OuterHeader(
            length: UInt32(total),
            type: RSBA1Constants.pktTypeData,
            sequence: nextControlSeq(),
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: total)
        data.writeU16BE(1, at: 0x40)
        let base = RSBA1Constants.capabilitiesHeaderSize
        data.writeBytes((0..<16).map { UInt8($0 + 1) }, at: base)
        data.writeBytes(advertisedName.utf8.prefix(31), at: base + 0x10)
        data.writeBytes("Audio".utf8, at: base + 0x30)
        data.writeU8(advertisedCIVAddress, at: base + 0x52)
        data.writeU16LE(0x00FF, at: base + 0x53)
        data.writeU16LE(0x00FF, at: base + 0x55)
        data.writeU32BE(115_200, at: base + 0x5A)
        return data
    }

    private func makeConnInfoNotice(
        senderID: UInt32,
        receiverID: UInt32,
        seq: UInt16,
        tokRequest: UInt16,
        token: UInt32,
        isBusy: Bool,
        computerName: String
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.connInfoSize),
            type: RSBA1Constants.pktTypeData,
            sequence: seq,
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.connInfoSize)
        data.writeU8(0x02, at: 0x14)
        data.writeU16LE(tokRequest, at: 0x1A)
        data.writeU32LE(token, at: 0x1C)
        data.writeBytes(advertisedName.utf8.prefix(31), at: 0x40)
        data.writeU32LE(isBusy ? 1 : 0, at: 0x60)
        data.writeBytes(computerName.utf8.prefix(15), at: 0x64)
        return data
    }

    private func makeStreamStatus(
        senderID: UInt32,
        receiverID: UInt32,
        civPort: UInt16,
        audioPort: UInt16
    ) -> Data {
        var data = RSBA1OuterHeader(
            length: UInt32(RSBA1Constants.statusSize),
            type: RSBA1Constants.pktTypeData,
            sequence: nextControlSeq(),
            senderID: senderID,
            receiverID: receiverID
        ).encode(totalLength: RSBA1Constants.statusSize)
        data.writeU32LE(0, at: 0x30)
        data.writeU8(0x00, at: 0x40)
        data.writeU16BE(civPort, at: 0x42)
        data.writeU16BE(audioPort, at: 0x46)
        return data
    }
}

private final class SocketQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [any UDPDatagramSocket] = []

    func enqueue(_ items: [any UDPDatagramSocket]) {
        lock.lock()
        defer { lock.unlock() }
        sockets.append(contentsOf: items)
    }

    func dequeue() -> any UDPDatagramSocket {
        lock.lock()
        defer { lock.unlock() }
        return sockets.removeFirst()
    }
}
