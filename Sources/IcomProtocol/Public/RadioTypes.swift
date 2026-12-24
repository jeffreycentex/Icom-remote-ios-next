// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum RadioProfile: String, Codable, CaseIterable, Sendable {
    case ic7300mk2
    case ic705

    public var name: String {
        switch self {
        case .ic7300mk2: "IC-7300MK2"
        case .ic705: "IC-705"
        }
    }

    public var defaultCIVAddress: UInt8 {
        switch self {
        case .ic7300mk2: 0xB6
        case .ic705: 0xA4
        }
    }

    /// Published receive coverage, in ascending order. The IC-705 has a gap from 200 to 400 MHz.
    public var receiveRanges: [ClosedRange<UInt64>] {
        switch self {
        case .ic7300mk2: [30_000...74_800_000]
        case .ic705: [30_000...199_999_999, 400_000_000...470_000_000]
        }
    }

    public var minFrequencyHz: UInt64 { receiveRanges[0].lowerBound }
    public var maxFrequencyHz: UInt64 { receiveRanges[receiveRanges.count - 1].upperBound }

    public func canReceive(_ hz: UInt64) -> Bool {
        receiveRanges.contains { $0.contains(hz) }
    }

    /// e.g. "0.03–74.8 MHz" or "0.03–199.999999, 400–470 MHz".
    public var receiveRangeText: String {
        receiveRanges
            .map { "\(FrequencyInput.megahertz($0.lowerBound))–\(FrequencyInput.megahertz($0.upperBound))" }
            .joined(separator: ", ") + " MHz"
    }

    /// Steps along the tuning grid, jumping over gaps in receive coverage.
    public func step(_ hz: UInt64, by step: TuningStep, direction: Int) -> UInt64 {
        let next = FrequencyInput.step(hz, by: step, direction: direction, minHz: minFrequencyHz, maxHz: maxFrequencyHz)
        guard !canReceive(next) else { return next }
        if direction > 0 {
            return receiveRanges.first { $0.lowerBound > next }?.lowerBound ?? hz
        }
        guard let below = receiveRanges.last(where: { $0.upperBound < next }) else { return hz }
        let size = UInt64(max(1, step.rawValue))
        return max(below.lowerBound, below.upperBound / size * size)
    }

    public var supportsToneTuning: Bool {
        self == .ic7300mk2
    }

    public var supportsAttenuator: Bool {
        self == .ic7300mk2
    }

    public var supportedModes: [RadioMode] {
        switch self {
        case .ic7300mk2: [.usb, .lsb, .cw, .am, .fm]
        case .ic705: [.usb, .lsb, .cw, .am, .fm, .wfm]
        }
    }

    public func supportsPreamp2(atFrequencyHz hz: UInt64) -> Bool {
        switch self {
        case .ic7300mk2: true
        case .ic705: hz == 0 || hz < 74_800_000
        }
    }

    public var dataModMenuItem: UInt16 {
        switch self {
        case .ic7300mk2: 0x0085
        case .ic705: 0x0119
        }
    }

    public var dataOffModMenuItem: UInt16 {
        switch self {
        case .ic7300mk2: 0x0084
        case .ic705: 0x0118
        }
    }

    public var lanModValue: UInt8 {
        switch self {
        case .ic7300mk2: 5
        case .ic705: 3
        }
    }

    public var micUSBModValue: UInt8 {
        switch self {
        case .ic7300mk2: 3
        case .ic705: 2
        }
    }

    public var modSourceNames: [String] {
        switch self {
        case .ic7300mk2: ["MIC", "USB", "ACC", "MIC+USB", "MIC+ACC", "LAN"]
        case .ic705: ["MIC", "USB", "MIC+USB", "WLAN"]
        }
    }

    /// Valid local-operation restore targets (never `MIC` alone and never `LAN`/`WLAN`).
    public var selectableRestoreModValues: [UInt8] {
        switch self {
        case .ic7300mk2: [3, 1, 2, 4] // MIC+USB, USB, ACC, MIC+ACC
        case .ic705: [2, 1]          // MIC+USB, USB
        }
    }

    public func sourceName(for value: UInt8?) -> String {
        guard let value else { return "Unknown" }
        let idx = Int(value)
        return idx < modSourceNames.count ? modSourceNames[idx] : "Unknown (\(value))"
    }
}

public struct RadioConnectionConfig: Equatable, Sendable {
    public var host: String
    public var controlPort: UInt16
    public var defaultCIVPort: UInt16
    public var defaultAudioPort: UInt16
    public var profile: RadioProfile
    public var username: String
    public var password: String
    public var clientName: String

    public init(
        host: String,
        controlPort: UInt16 = 50001,
        defaultCIVPort: UInt16 = 50002,
        defaultAudioPort: UInt16 = 50003,
        profile: RadioProfile = .ic7300mk2,
        username: String,
        password: String,
        clientName: String = "icom-pc"
    ) {
        self.host = host
        self.controlPort = controlPort
        self.defaultCIVPort = defaultCIVPort
        self.defaultAudioPort = defaultAudioPort
        self.profile = profile
        self.username = username
        self.password = password
        self.clientName = clientName
    }

    public static func credentialValidationIssue(for text: String) -> String? {
        guard text.unicodeScalars.allSatisfy({ (32...126).contains($0.value) }) else {
            return "Use printable ASCII characters only."
        }
        guard text.utf8.count <= 16 else {
            return "Maximum 16 characters (16 ASCII bytes)."
        }
        return nil
    }
}

public enum RadioMode: String, Codable, CaseIterable, Sendable {
    case usb
    case lsb
    case cw
    case am
    case fm
    case wfm

    public var civCode: UInt8 {
        switch self {
        case .lsb: 0x00
        case .usb: 0x01
        case .am: 0x02
        case .cw: 0x03
        case .fm: 0x05
        case .wfm: 0x06
        }
    }

    public init?(civCode: UInt8) {
        switch civCode {
        case 0x00: self = .lsb
        case 0x01: self = .usb
        case 0x02: self = .am
        case 0x03: self = .cw
        case 0x05: self = .fm
        case 0x06: self = .wfm
        default: return nil
        }
    }

    /// Whether voice PTT microphone transmit is permitted in this mode.
    public var supportsVoicePTT: Bool {
        switch self {
        case .usb, .lsb, .am, .fm: true
        case .cw, .wfm: false
        }
    }

    /// Whether Icom CI-V `1A 06` DATA mode applies to this operating mode.
    public var supportsDataMode: Bool {
        switch self {
        case .usb, .lsb, .am, .fm: true
        case .cw, .wfm: false
        }
    }

    /// IF width in Hz for a `1A 03` index, or nil when the radio doesn't use `1A 03` in that mode.
    static func filterWidthHz(forCIVCode code: UInt8, index: Int) -> Int? {
        switch code {
        case 0x00, 0x01, 0x03, 0x04, 0x07, 0x08: // SSB, CW, RTTY
            guard (0...40).contains(index) else { return nil }
            return index < 10 ? 50 * (index + 1) : 600 + 100 * (index - 10)
        case 0x02: // AM
            guard (0...49).contains(index) else { return nil }
            return 200 * (index + 1)
        default:
            return nil
        }
    }

    /// Whether `1A 03` can be read in this mode. FM widths are fixed; the radio rejects the query.
    static func hasAdjustableWidth(civCode code: UInt8) -> Bool {
        filterWidthHz(forCIVCode: code, index: 0) != nil
    }

    public static func displayName(forCIVCode code: UInt8) -> String {
        switch code {
        case 0x00: "LSB"
        case 0x01: "USB"
        case 0x02: "AM"
        case 0x03: "CW"
        case 0x04: "RTTY"
        case 0x05: "FM"
        case 0x06: "WFM"
        case 0x07: "CW-R"
        case 0x08: "RTTY-R"
        case 0x17: "DV"
        case 0x22: "DD"
        default: String(format: "Mode 0x%02X", code)
        }
    }
}

public enum ModulationPath: String, Codable, CaseIterable, Sendable {
    case data
    case voice

    public var label: String {
        switch self {
        case .data: "DATA MOD"
        case .voice: "DATA OFF MOD"
        }
    }

    public var journalSuffix: String {
        switch self {
        case .data: "DATA_MOD"
        case .voice: "DATA_OFF_MOD"
        }
    }

    public func menuItem(for profile: RadioProfile) -> UInt16 {
        switch self {
        case .data: profile.dataModMenuItem
        case .voice: profile.dataOffModMenuItem
        }
    }
}

public enum TuneKind: String, Codable, CaseIterable, Sendable {
    case lowPower
    case powered
    case auto
}

public enum PreampMode: UInt8, Codable, CaseIterable, Sendable {
    case off = 0x00
    case preamp1 = 0x01
    case preamp2 = 0x02

    public var label: String {
        switch self {
        case .off: "P.AMP OFF"
        case .preamp1: "P.AMP 1"
        case .preamp2: "P.AMP 2"
        }
    }

    public var shortLabel: String {
        switch self {
        case .off: "P.AMP"
        case .preamp1: "P.AMP 1"
        case .preamp2: "P.AMP 2"
        }
    }

    public func next(supportsPreamp2: Bool = true) -> PreampMode {
        switch self {
        case .off: .preamp1
        case .preamp1: supportsPreamp2 ? .preamp2 : .off
        case .preamp2: .off
        }
    }
}

public enum TuningStep: Int, Codable, CaseIterable, Identifiable, Sendable {
    case hz100 = 100
    case hz500 = 500
    case khz1 = 1_000
    case khz2_5 = 2_500
    case khz5 = 5_000
    case khz12_5 = 12_500
    case khz25 = 25_000

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .hz100: "100 Hz"
        case .hz500: "500 Hz"
        case .khz1: "1 kHz"
        case .khz2_5: "2.5 kHz"
        case .khz5: "5 kHz"
        case .khz12_5: "12.5 kHz"
        case .khz25: "25 kHz"
        }
    }

    public var shortLabel: String {
        switch self {
        case .hz100: "100"
        case .hz500: "500"
        case .khz1: "1k"
        case .khz2_5: "2.5k"
        case .khz5: "5k"
        case .khz12_5: "12.5k"
        case .khz25: "25k"
        }
    }

    public var next: TuningStep {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .khz1 }
        return all[(idx + 1) % all.count]
    }
}

public enum VFOSlot: UInt8, Codable, CaseIterable, Sendable {
    case vfoA = 0x00
    case vfoB = 0x01

    public var label: String {
        switch self {
        case .vfoA: "VFO A"
        case .vfoB: "VFO B"
        }
    }
}

public enum SplitDuplexMode: UInt8, Codable, CaseIterable, Sendable {
    case off = 0x00
    case split = 0x01
    case dupMinus = 0x11
    case dupPlus = 0x12

    public var label: String {
        switch self {
        case .off: "Simplex"
        case .split: "SPLIT"
        case .dupMinus: "DUP−"
        case .dupPlus: "DUP+"
        }
    }
}

public enum RepeaterToneMode: String, Codable, CaseIterable, Sendable {
    case off
    case tone
    case tsql

    public var label: String {
        switch self {
        case .off: "Off"
        case .tone: "TONE"
        case .tsql: "TSQL"
        }
    }
}

public enum CTCSSTone {
    public static let standardTenthsHz: [UInt16] = [
        670, 693, 719, 744, 770, 797, 825, 854, 885, 915,
        948, 974, 1000, 1035, 1072, 1109, 1148, 1188, 1230, 1273,
        1318, 1365, 1413, 1462, 1514, 1567, 1598, 1622, 1655, 1679,
        1713, 1738, 1773, 1799, 1835, 1862, 1899, 1928, 1966, 1995,
        2035, 2065, 2107, 2181, 2257, 2291, 2336, 2418, 2503, 2541
    ]

    public static func format(_ tenthsHz: UInt16, includeUnit: Bool = true) -> String {
        let whole = tenthsHz / 10
        let frac = tenthsHz % 10
        return includeUnit ? "\(whole).\(frac) Hz" : "\(whole).\(frac)"
    }
}

public enum SessionPhase: String, Codable, Equatable, Sendable {
    case disconnected
    case connecting
    case ready
    case transmitting
    case tuning
    case disconnecting
    case failed

    public var hasOpenSession: Bool {
        switch self {
        case .ready, .transmitting, .tuning: true
        case .disconnected, .connecting, .disconnecting, .failed: false
        }
    }
}

public struct RadioState: Equatable, Sendable {
    public var phase: SessionPhase = .disconnected
    public var connectedRadioName: String = ""
    public var civAddress: UInt8 = 0xB6
    public var frequencyHz: UInt64 = 0
    public var mode: RadioMode = .usb
    public var unsupportedModeCode: UInt8? = nil
    public var dataMode: Bool = false
    public var filter: Int = 1
    /// Raw `1A 03` IF width index for the current mode and filter; nil until the radio reports it.
    public var filterWidthIndex: Int? = nil
    public var preamp: PreampMode = .off
    public var attenuatorEnabled: Bool = false
    public var noiseBlankerEnabled: Bool = false
    public var noiseBlankerLevelRaw: UInt8 = 128
    public var noiseBlankerLevelPercent: Int = 50
    public var noiseReductionEnabled: Bool = false
    public var noiseReductionLevelRaw: UInt8 = 128
    public var noiseReductionLevelPercent: Int = 50
    public var autoNotchEnabled: Bool = false
    public var compressorEnabled: Bool = false
    public var ovfDetected: Bool = false
    public var rfGainRaw: UInt8 = 255
    public var rfGainPercent: Int = 100
    public var activeVFO: VFOSlot = .vfoA
    public var splitDuplexMode: SplitDuplexMode = .off
    public var repeaterToneMode: RepeaterToneMode = .off
    public var repeaterToneTenthsHz: UInt16 = 885
    public var rfPowerRaw: UInt8 = 0
    public var rfPowerPercent: Int = 0
    public var sMeterRaw: Int = 0
    public var outputPowerRaw: Int = 0
    public var swrRaw: Int = 0
    public var hasTxMeters: Bool = false
    public var tunerState: Int = 0
    public var isTransmitting: Bool = false
    /// Explicit PTT unlock gate ("Arm voice") owned and enforced by the protocol actor.
    public var isPTTArmed: Bool = false
    public var isTuning: Bool = false
    public var transmitUncertain: Bool = false
    public var tuneRestorePending: Bool = false
    public var modRestorePending: Bool = false
    public var dataModSource: UInt8? = nil
    public var voiceModSource: UInt8? = nil
    public var managesDataMod: Bool = true
    public var managesVoiceMod: Bool = true
    public var rttMilliseconds: Int = 0
    public var statusMessage: String = "Disconnected"

    public init() {}

    var modeCIVCode: UInt8 { unsupportedModeCode ?? mode.civCode }

    /// Passband of the selected filter, or nil if unknown.
    public var filterWidthHz: Int? {
        if unsupportedModeCode == nil && mode == .fm {
            return [1: 15_000, 2: 10_000, 3: 7_000][filter]
        }
        return filterWidthIndex.flatMap { RadioMode.filterWidthHz(forCIVCode: modeCIVCode, index: $0) }
    }

    /// e.g. "500 Hz", "2.4 kHz"; nil if unknown.
    public var filterWidthText: String? {
        guard let hz = filterWidthHz else { return nil }
        if hz < 1_000 { return "\(hz) Hz" }
        let tenths = hz % 1_000 / 100
        return tenths == 0 ? "\(hz / 1_000) kHz" : "\(hz / 1_000).\(tenths) kHz"
    }

    public var operatingModeDisplay: String {
        if let code = unsupportedModeCode {
            return RadioMode.displayName(forCIVCode: code)
        }
        return mode.rawValue.uppercased()
    }

    public var vfoSummaryBadge: String {
        switch splitDuplexMode {
        case .split:
            return "SPLIT"
        case .dupMinus, .dupPlus:
            if repeaterToneMode != .off {
                return "\(splitDuplexMode.label) \(CTCSSTone.format(repeaterToneTenthsHz, includeUnit: false))"
            }
            return splitDuplexMode.label
        case .off:
            if mode == .fm && repeaterToneMode != .off {
                let prefix = repeaterToneMode == .tsql ? "TSQ" : "T"
                return "\(prefix) \(CTCSSTone.format(repeaterToneTenthsHz, includeUnit: false))"
            }
            return activeVFO.label
        }
    }

    public var hasNonDefaultVFOSplitOrTone: Bool {
        splitDuplexMode != .off || activeVFO != .vfoA || (mode == .fm && repeaterToneMode != .off)
    }
}

public enum RadioClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidCredentials(String)
    case authenticationFailed
    case radioBusy(String)
    case handshakeTimeout(String)
    case protocolError(String)
    case commandTimeout(String)
    case transmitLocked(String)
    case invalidInput(String)
    case disconnected(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidCredentials(let msg),
             .handshakeTimeout(let msg),
             .protocolError(let msg),
             .commandTimeout(let msg),
             .transmitLocked(let msg),
             .invalidInput(let msg),
             .disconnected(let msg):
            return msg
        case .authenticationFailed:
            return "Radio rejected the username or password."
        case .radioBusy(let client):
            return client.isEmpty
                ? "The radio is in use by another client."
                : "The radio is in use by \(client)."
        case .cancelled:
            return "Operation cancelled."
        }
    }
}

public enum RadioClientEvent: Equatable, Sendable {
    case stateChanged(RadioState)
    case log(String)
    case error(RadioClientError)
    case pttAutoStopped(String)
    /// The session ended without being asked to. Sent after teardown, so reconnecting is safe.
    case linkLost(String)
}
