// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Platform-neutral snapshot of active audio input/output hardware ports used to filter
/// self-triggered `AVAudioSession` category/configuration notifications from real route changes.
public struct AudioRouteSignature: Equatable, Sendable {
    public let inputPortUIDs: [String]
    public let outputPortUIDs: [String]
    public let outputPortTypes: [String]

    public init(
        inputPortUIDs: [String],
        outputPortUIDs: [String],
        outputPortTypes: [String]
    ) {
        self.inputPortUIDs = inputPortUIDs
        self.outputPortUIDs = outputPortUIDs
        self.outputPortTypes = outputPortTypes
    }
}

/// Normalized `AVAudioSession.RouteChangeReason` values for deterministic route-change filtering.
public enum AudioRouteChangeKind: Equatable, Sendable {
    case unknown
    case newDeviceAvailable
    case oldDeviceUnavailable
    case categoryChange
    case override
    case wakeFromSleep
    case noSuitableRouteForCategory
    case routeConfigurationChange

    public var displayReason: String {
        switch self {
        case .newDeviceAvailable: "New audio device connected"
        case .oldDeviceUnavailable: "Audio device disconnected"
        case .categoryChange: "Audio category changed"
        case .override: "Audio route overridden"
        case .wakeFromSleep: "Woke from sleep"
        case .noSuitableRouteForCategory: "No suitable audio route"
        case .routeConfigurationChange: "Route configuration changed"
        case .unknown: "Route changed"
        }
    }
}

/// Stateful filter ensuring software-initiated `setCategory` / sample-rate / buffer-duration updates
/// never masquerade as user/hardware audio route changes unless actual I/O devices changed.
public struct AudioRouteChangeFilter: Sendable {
    public private(set) var lastSignature: AudioRouteSignature?

    public init(initialSignature: AudioRouteSignature? = nil) {
        self.lastSignature = initialSignature
    }

    public mutating func recordActiveRoute(_ signature: AudioRouteSignature) {
        lastSignature = signature
    }

    public mutating func reset() {
        lastSignature = nil
    }

    /// Returns `true` only when a user-visible or hardware-level route transition occurred while active.
    public mutating func shouldNotifyRouteChange(
        kind: AudioRouteChangeKind,
        newSignature: AudioRouteSignature,
        isRunning: Bool,
        isConfiguring: Bool
    ) -> Bool {
        let previous = lastSignature
        lastSignature = newSignature

        guard isRunning, !isConfiguring else {
            return false
        }

        // Software category transitions (.playAndRecord <-> .playback) are driven by the app itself,
        // never by an external hardware plug/unplug or route picker action.
        if kind == .categoryChange {
            return false
        }

        if kind == .noSuitableRouteForCategory {
            return true
        }

        guard let previous else {
            return false
        }

        let outputsChanged =
            newSignature.outputPortUIDs != previous.outputPortUIDs
            || newSignature.outputPortTypes != previous.outputPortTypes

        if kind == .routeConfigurationChange || kind == .unknown || kind == .wakeFromSleep {
            // Sample-rate / IO-buffer / input-bus attach settlements after activate() fire
            // .routeConfigurationChange without changing output ports or swapping active mics.
            let activeMicSwapped =
                !previous.inputPortUIDs.isEmpty
                && !newSignature.inputPortUIDs.isEmpty
                && newSignature.inputPortUIDs != previous.inputPortUIDs
            return outputsChanged || activeMicSwapped
        }

        return newSignature != previous
    }
}
