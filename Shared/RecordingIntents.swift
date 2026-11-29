// SPDX-License-Identifier: GPL-3.0-or-later
import AppIntents
import Foundation

/// Starts audio recording for the active radio session from the Live Activity or Shortcuts.
struct StartRadioRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Radio Recording"
    static let description = IntentDescription("Starts recording received radio audio to a WAV file.")
    static let supportedModes: IntentModes = [.background]

    @Parameter(title: "Session ID")
    var sessionID: String?

    init() {}

    init(sessionID: UUID) {
        self.sessionID = sessionID.uuidString
    }

    func perform() async throws -> some IntentResult {
        #if RADIO_APP
        let parsedID = sessionID.flatMap(UUID.init(uuidString:))
        await RadioAppModel.shared.setRecordingFromIntent(true, sessionID: parsedID)
        #endif
        return .result()
    }
}

/// Stops audio recording for the active radio session from the Live Activity or Shortcuts.
struct StopRadioRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Radio Recording"
    static let description = IntentDescription("Stops recording received radio audio.")
    static let supportedModes: IntentModes = [.background]

    @Parameter(title: "Session ID")
    var sessionID: String?

    init() {}

    init(sessionID: UUID) {
        self.sessionID = sessionID.uuidString
    }

    func perform() async throws -> some IntentResult {
        #if RADIO_APP
        let parsedID = sessionID.flatMap(UUID.init(uuidString:))
        await RadioAppModel.shared.setRecordingFromIntent(false, sessionID: parsedID)
        #endif
        return .result()
    }
}

/// Exposes radio recording controls to Siri and Shortcuts.
struct RadioRecordingShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRadioRecordingIntent(),
            phrases: [
                "Start recording in \(.applicationName)",
                "Record radio audio with \(.applicationName)"
            ],
            shortTitle: "Start Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: StopRadioRecordingIntent(),
            phrases: [
                "Stop recording in \(.applicationName)",
                "Stop radio recording in \(.applicationName)"
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.circle"
        )
    }
}
