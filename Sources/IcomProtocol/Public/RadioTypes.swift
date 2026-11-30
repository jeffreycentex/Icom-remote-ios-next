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

    public var minFrequencyHz: UInt64 { 30_000 }

    public var maxFrequencyHz: UInt64 {
        switch self {
        case .ic7300mk2: 74_800_000
        case .ic705: 470_000_000
        }
    }

    public var supportsToneTuning: Bool {
        self == .ic7300mk2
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

    public var modSourceNames: [String] {
        switch self {
        case .ic7300mk2: ["MIC", "USB", "ACC", "MIC+USB", "MIC+ACC", "LAN"]
        case .ic705: ["MIC", "USB", "MIC+USB", "WLAN"]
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
    case am
    case fm

    public var civCode: UInt8 {
        switch self {
        case .lsb: 0x00
        case .usb: 0x01
        case .am: 0x02
        case .fm: 0x05
        }
    }

    public init?(civCode: UInt8) {
        switch civCode {
        case 0x00: self = .lsb
        case 0x01: self = .usb
        case 0x02: self = .am
        case 0x05: self = .fm
        default: return nil
        }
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
    public var preamp: PreampMode = .off
    public var noiseBlankerEnabled: Bool = false
    public var noiseReductionEnabled: Bool = false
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

    public var operatingModeDisplay: String {
        if let code = unsupportedModeCode {
            return RadioMode.displayName(forCIVCode: code)
        }
        return mode.rawValue.uppercased()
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
}
