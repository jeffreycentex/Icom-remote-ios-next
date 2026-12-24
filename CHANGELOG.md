# Changelog

All notable changes to **Icom Remote Next** are documented in this file.

## [Unreleased]

### Transmit Safety
- Releasing or disarming PTT before the radio confirms key-down no longer leaves it transmitting.
- A lost key-down reply, or a failure anywhere in a tune, now unkeys the radio. An unconfirmed key-up is retried until the radio reports receive.
- Low-power tune settings stay journaled until the radio confirms each one is restored.
- A stale state update can no longer cut the microphone just as transmit starts.
- PTT releases when iOS cancels the touch.

### Connection
- A silent link is detected after 15 seconds, or 5 while transmitting. The app then reconnects with backoff for up to 10 minutes, always disarmed.
- Unreachable hosts and denied Local Network access fail after 10 seconds with an explanation instead of hanging.
- A failed connect releases the radio's session, so it isn't left busy.
- An unreadable Keychain can no longer cause saved radios to be overwritten. Deleting the last radio also deletes its password.

### Audio & Recording
- Added a receive jitter buffer with Low, Normal and High settings.
- WAV headers are updated every 5 seconds, so a recording survives the app being killed.
- Recording stops and is saved when the link drops.

### Tuning & Interface
- New header with the radio, connection status, Connect, Recordings and Settings. Standby is now only in Settings; Wake still appears when disconnected.
- The frequency shows in kHz to 10 Hz (`14,074.00`), with the selected filter's width, read from the radio, below it.
- Modes and filters use segmented pickers.
- Record, mute, a new receive volume and the output picker share one row under the tune buttons. Volume doesn't affect recordings.
- Recordings can be played, shared and deleted in the app. Playback mutes the radio and locks PTT.
- Added 11 color themes. The log moved to Settings, which also shows the app version.
- New frequency keypad. Tuning, stepping and Quick Tunes are limited to each radio's receive coverage, including the IC-705's 200–400 MHz gap.
- A Quick Tune no longer changes the mode when its frequency was rejected.
- Error messages can be dismissed, and clear themselves while connected.
- Connect becomes Cancel while connecting. Tunes can be cancelled while transmitting.
- Low Power tune is hidden on the IC-705. Clearing all saved radios asks first.
- Added a Licenses screen in Settings.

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
- **CW and IC-705 WFM modes:** Added `CW` (both `IC-7300MK2` and `IC-705`) and `WFM` (`IC-705` only) to the mode row and Quick Tune preset editor; skips `1A 06` DATA mode writes and keeps voice PTT safely locked in `CW` and `WFM`.
- **High-contrast Dark Mode & color-blind accessibility:** Replaced bright pastel active fills on `NB`, `NR`, and `ANF` with deep high-luminance-contrast fills and semibold white text, made `Low Power` / `Powered` / `Auto Tune` full-width with crisp primary text, tinted `Disconnect` red when connected, and shaped `STOP` as a rounded rectangle matching `PTT Locked`.
- **Frequency display, inline tap-to-edit, and step controls:** Replaced the always-visible kHz text box with `FrequencyDisplay`: a fixed-format kHz readout with thousands grouping and 3 decimals (`14,074.000 kHz`), `.contentTransition(.numericText())`, tap-to-edit inline entry accepting kHz by default or `MHz` / `kHz` / `Hz` suffixes (validated against the active `IC-7300MK2` / `IC-705` frequency range), grid-aligned `−` / `+` repeat-step buttons with high-contrast Dark Mode styling and selection haptics, and a direct `Menu` picker for tuning step alongside the `VFO` badge.
- **Keep Screen Awake setting:** Added a **Keep Screen Awake** toggle in Connection Settings (default On) that sets `UIApplication.shared.isIdleTimerDisabled` while connecting or connected in the foreground, and can be turned off for background listening with the screen locked.
- **Playback-first audio & background/orientation stability:** `AudioSessionController` now runs in `.playback` (with valid empty options, avoiding `OSStatus -50`) while receive-only and only switches to `.playAndRecord` when **Arm voice** is enabled (dropping back to `.playback` on `.inactive` before `.background`). Eliminates `OSStatus 561017449` (`!pri`) errors and false disconnects on screen lock, orientation changes, and folds.
- **Grouped card surfaces & Quick Tune polish:** Switched dashboard cards to iOS grouped backgrounds (`systemGroupedBackground` / `secondarySystemGroupedBackground`), added interactive scroll keyboard dismissal, and added SF Symbols to Quick Tune context menus.
- **iOS 27.2 deployment target:** Bumped minimum iOS deployment target from `27.1` to `27.2` in `Package.swift` and `IcomRemote.xcodeproj`.
- **PTT accessibility & haptics:** `HoldPTTButton` now provides tactile haptic feedback on key-down/key-up, button traits, and a default `.accessibilityAction` toggle for VoiceOver and Switch Control alongside the named transmit actions.

### Tests
- Added unit tests for `CW` on both radios, `WFM` restricted to `IC-705`, and voice PTT locking in non-voice modes.
- Added unit tests for `FrequencyInput.displayKHz`, `rangeText`, `parseUserInput` (with `IC-7300MK2` / `IC-705` bounds), and grid-aligned `step`.
- Added unit tests for `UDPStreamActor` mismatched `senderID` rejection and `CIVCommandEngine` early-reply capture during `send`.
