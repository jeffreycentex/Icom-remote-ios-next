// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Thread-safe, Foundation-only boundary between the UI/App layer and the RS-BA1 protocol engine.
public protocol RadioClientProtocol: Sendable {
    nonisolated var events: AsyncStream<RadioClientEvent> { get }
    /// Ordered 48 kHz mono 16-bit signed little-endian PCM payloads from the radio.
    nonisolated var rxAudioFrames: AsyncStream<Data> { get }

    func connect(config: RadioConnectionConfig) async throws
    func disconnect() async

    func setFrequencyHz(_ hz: UInt64) async throws
    func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async throws
    func setPreamp(_ mode: PreampMode) async throws
    func setNoiseBlanker(_ enabled: Bool) async throws
    func setNoiseReduction(_ enabled: Bool) async throws
    func setRFPowerPercent(_ percent: Int) async throws
    func setModulationManagement(_ path: ModulationPath, enabled: Bool) async throws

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
