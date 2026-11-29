// SPDX-License-Identifier: GPL-3.0-or-later
import ActivityKit
import Foundation
import IcomProtocol

/// Serializes ActivityKit Live Activity lifecycle, 5s routine throttling, and 30s stale deadlines.
@MainActor
final class RadioActivityController {
    private static let throttleInterval: TimeInterval = 5.0
    private static let staleInterval: TimeInterval = 30.0

    private var currentActivityID: String?
    private var currentSessionID: UUID?
    private var lastPublishedState: RadioActivityAttributes.ContentState?
    private var lastPublishDate: Date = .distantPast
    private var serializedTask: Task<Void, Never>?

    init() {
        cleanupOrphanedActivities()
    }

    func cleanupOrphanedActivities() {
        enqueue {
            await Self.endAllActivities()
            self.currentActivityID = nil
            self.currentSessionID = nil
            self.lastPublishedState = nil
            self.lastPublishDate = .distantPast
        }
    }

    func sync(
        sessionID: UUID,
        radioName: String,
        state: RadioState,
        isRecording: Bool,
        recordingStartDate: Date?,
        canRecord: Bool
    ) {
        guard state.phase.hasOpenSession else {
            end()
            return
        }

        let contentState = Self.makeContentState(
            radioState: state,
            isRecording: isRecording,
            recordingStartDate: recordingStartDate,
            canRecord: canRecord
        )

        let sessionChanged = currentSessionID != sessionID
        let stateChanged = Self.hasMaterialChange(from: lastPublishedState, to: contentState)
        let now = Date.now
        let throttleElapsed = now.timeIntervalSince(lastPublishDate) >= Self.throttleInterval

        guard sessionChanged || stateChanged || throttleElapsed else {
            return
        }

        lastPublishedState = contentState
        lastPublishDate = now
        let resolvedName = radioName.isEmpty ? "Icom Radio" : radioName
        let staleDate = now.addingTimeInterval(Self.staleInterval)

        enqueue {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

            if sessionChanged || self.currentActivityID == nil {
                if let existingID = self.currentActivityID {
                    await Self.endActivity(id: existingID)
                    self.currentActivityID = nil
                }
                let attributes = RadioActivityAttributes(radioName: resolvedName, sessionID: sessionID)
                let content = ActivityContent(state: contentState, staleDate: staleDate)
                do {
                    self.currentActivityID = try Self.requestActivity(attributes: attributes, content: content)
                    self.currentSessionID = sessionID
                } catch {
                    self.currentActivityID = nil
                    self.currentSessionID = nil
                }
                return
            }

            if let activityID = self.currentActivityID {
                let content = ActivityContent(state: contentState, staleDate: staleDate)
                await Self.updateActivity(id: activityID, content: content)
            }
        }
    }

    func end() {
        lastPublishedState = nil
        lastPublishDate = .distantPast
        currentSessionID = nil

        enqueue {
            if let activityID = self.currentActivityID {
                await Self.endActivity(id: activityID)
                self.currentActivityID = nil
            }
            await Self.endAllActivities()
        }
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = serializedTask
        serializedTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private nonisolated static func requestActivity(
        attributes: RadioActivityAttributes,
        content: ActivityContent<RadioActivityAttributes.ContentState>
    ) throws -> String {
        let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
        return activity.id
    }

    private nonisolated static func updateActivity(
        id: String,
        content: ActivityContent<RadioActivityAttributes.ContentState>
    ) async {
        for activity in Activity<RadioActivityAttributes>.activities where activity.id == id {
            await activity.update(content)
        }
    }

    private nonisolated static func endActivity(id: String) async {
        for activity in Activity<RadioActivityAttributes>.activities where activity.id == id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private nonisolated static func endAllActivities() async {
        for activity in Activity<RadioActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private static func makeContentState(
        radioState: RadioState,
        isRecording: Bool,
        recordingStartDate: Date?,
        canRecord: Bool
    ) -> RadioActivityAttributes.ContentState {
        let freqText = radioState.frequencyHz > 0
            ? FrequencyInput.kilohertz(radioState.frequencyHz)
            : "—"
        var modeParts = [radioState.operatingModeDisplay]
        if radioState.dataMode {
            modeParts.append("DATA")
        }
        modeParts.append("FIL\(max(1, min(3, radioState.filter)))")

        let status: RadioActivityAttributes.ContentState.ActivityStatus
        if radioState.transmitUncertain {
            status = .txUncertain
        } else if radioState.isTransmitting {
            status = .transmitting
        } else if radioState.isTuning {
            status = .tuning
        } else {
            status = .receiving
        }

        return RadioActivityAttributes.ContentState(
            frequencyKHz: freqText,
            modeSummary: modeParts.joined(separator: " · "),
            status: status,
            isRecording: isRecording,
            recordingStartDate: recordingStartDate,
            canRecord: canRecord,
            updatedAt: .now
        )
    }

    private static func hasMaterialChange(
        from previous: RadioActivityAttributes.ContentState?,
        to next: RadioActivityAttributes.ContentState
    ) -> Bool {
        guard let previous else { return true }
        return previous.frequencyKHz != next.frequencyKHz
            || previous.modeSummary != next.modeSummary
            || previous.status != next.status
            || previous.isRecording != next.isRecording
            || previous.recordingStartDate != next.recordingStartDate
            || previous.canRecord != next.canRecord
    }
}
