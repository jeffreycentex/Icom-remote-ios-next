# Changelog

All notable changes to **Icom Remote Next** are documented in this file.

## [Unreleased]

### Security & Transport Hardening
- **Inbound `senderID` validation:** `UDPStreamActor` now drops post-handshake packets whose `senderID` does not match the negotiated `remoteSID` (while exempting control-stream `TokenResponse` `0x40` and `ConnInfoNotice` `0x90` session updates), and avoids resetting the receive timestamp on dropped packets.
- **UDP receive error backoff:** `NWDatagramSocket.scheduleReceive` now applies capped exponential backoff (50 ms–500 ms) on repeated non-`ECANCELED` receive errors to prevent tight CPU spin loops on wedged network paths.
- **Persistent per-install client name:** `RadioAppModel` generates and persists an `icom-ios-XXXX` client identifier in `UserDefaults` so multiple iOS devices do not collide in RS-BA1 busy detection while preserving same-device session reclaim.

### Reliability & Correctness
- **TX audio send failure detection:** Consecutive `sendTxPCM48kMono16` failures during voice transmit are now tracked; after 5 consecutive failures, the app logs the error, displays a banner, and disarms/stops PTT instead of silently transmitting dead air.
- **Early CI-V reply capture:** `CIVCommandEngine` now captures matching CI-V replies that arrive before `send` returns on fast LAN paths.
- **Unified TX timeout source of truth:** `RadioClientProtocol` / `RSBA1ClientActor` now expose `maxTransmitDuration`, and `RadioAppModel` derives its TX countdown directly from it.
- **Keychain error surfacing:** Keychain save failures during connect and delete failures in `ConnectionSettingsView` are now surfaced to the user instead of silently ignored.
- **Persisted pending recording exports:** `RecordingCoordinator` now persists `failedExports` filenames in `UserDefaults` across app restarts and prunes missing files on launch.

### Platform & UX
- **iOS 27.2 deployment target:** Bumped minimum iOS deployment target from `27.1` to `27.2` in `Package.swift` and `IcomRemote.xcodeproj`.
- **PTT accessibility & haptics:** `HoldPTTButton` now provides tactile haptic feedback on key-down/key-up, button traits, and a default `.accessibilityAction` toggle for VoiceOver and Switch Control alongside the named transmit actions.

### Tests
- Added unit tests for `UDPStreamActor` mismatched `senderID` rejection and `CIVCommandEngine` early-reply capture during `send`.
