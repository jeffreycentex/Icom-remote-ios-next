// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Thread-safe, Foundation-only boundary between the UI/App layer and the RS-BA1 protocol engine.
public protocol RadioClientProtocol: Sendable {
    nonisolated var events: AsyncStream<RadioClientEvent> { get }
    /// Ordered 48 kHz mono 16-bit signed little-endian PCM payloads from the radio.
    nonisolated var rxAudioFrames: AsyncStream<Data> { get }
    /// Maximum continuous voice transmit duration enforced by the client engine.
    nonisolated var maxTransmitDuration: Duration { get }

    func connect(config: RadioConnectionConfig) async throws
    func wakeAndConnect(config: RadioConnectionConfig) async throws
    func disconnect() async
    /// Fast teardown for app termination (`applicationWillTerminate`) that immediately sends
    /// unkey (if needed), CI-V close, stream disconnects, and token removal without blocking on CI-V replies.
    func disconnectForTermination() async
    func powerOffAndDisconnect() async throws

    func setFrequencyHz(_ hz: UInt64) async throws
    func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async throws
    func setPreamp(_ mode: PreampMode) async throws
    func setAttenuator(_ enabled: Bool) async throws
    func setNoiseBlanker(_ enabled: Bool) async throws
    func setNoiseBlankerLevelPercent(_ percent: Int) async throws
    func setNoiseReduction(_ enabled: Bool) async throws
    func setNoiseReductionLevelPercent(_ percent: Int) async throws
    func setAutoNotch(_ enabled: Bool) async throws
    func setCompressor(_ enabled: Bool) async throws
    func setRFGainPercent(_ percent: Int) async throws
    func selectVFO(_ slot: VFOSlot) async throws
    func equalizeVFOs() async throws
    func swapVFOs() async throws
    func setSplitDuplex(_ mode: SplitDuplexMode) async throws
    func setRepeaterToneMode(_ mode: RepeaterToneMode) async throws
    func setRepeaterToneTenthsHz(_ tenthsHz: UInt16) async throws
    func setRFPowerPercent(_ percent: Int) async throws
    func setModulationManagement(_ path: ModulationPath, enabled: Bool) async throws
    func setModulationRestoreTarget(_ path: ModulationPath, source: UInt8?) async

    /// Explicit unlock gate ("Arm voice"). `startPTT()` refuses to key unless `isPTTArmed` is true.
    /// Automatically resets to `false` on disconnect, emergency stop, TX timeout, or error.
    func setPTTArmed(_ armed: Bool) async throws
    func startPTT() async throws
    func stopPTT(reason: String, forceRadioUnkey: Bool) async
    /// Submits 48 kHz mono PCM16LE samples (segmented into 20 ms / 1920-byte frames -> 1364 + 556 byte UDP packets).
    func sendTxPCM48kMono16(_ pcmData: Data) async throws

    func runTune(_ kind: TuneKind) async throws
    func cancelTune() async
}

public extension RadioClientProtocol {
    nonisolated var maxTransmitDuration: Duration {
        RSBA1TimingConfig.standard.maxTransmitDuration
    }
}
