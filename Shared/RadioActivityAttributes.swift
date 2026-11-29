// SPDX-License-Identifier: GPL-3.0-or-later
import ActivityKit
import Foundation

/// Live Activity attributes and dynamic state shared between the main app and the WidgetKit extension.
struct RadioActivityAttributes: ActivityAttributes, Sendable {
    let radioName: String
    let sessionID: UUID

    struct ContentState: Codable, Hashable, Sendable {
        enum ActivityStatus: String, Codable, Hashable, Sendable {
            case receiving
            case transmitting
            case tuning
            case txUncertain

            var label: String {
                switch self {
                case .receiving: "RX"
                case .transmitting: "TX"
                case .tuning: "Tuning"
                case .txUncertain: "TX?"
                }
            }
        }

        var frequencyKHz: String
        var modeSummary: String
        var status: ActivityStatus
        var isRecording: Bool
        var recordingStartDate: Date?
        var canRecord: Bool
        var updatedAt: Date
    }
}
