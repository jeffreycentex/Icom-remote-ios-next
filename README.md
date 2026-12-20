# Icom Remote Next for iPhone

Clean-slate native Swift 6 / iOS 27.2 remote radio client for the **Icom IC-7300MK2** and **IC-705**, implementing the Icom RS-BA1 three-lane UDP protocol directly from the authoritative **kappanhang** and **wfview** specifications.

## Architecture

The codebase enforces strict Swift 6 concurrency (`SWIFT_STRICT_CONCURRENCY = complete`) across three decoupled layers:

1. **Minimal Transport & Framing (`Sources/IcomProtocol/Packets`, `Sources/IcomProtocol/Transport`)**
   - `RSBA1Packets` & `Passcode`: Exact wire layouts matching `wfview` `packettypes.h` and `kappanhang` captures (16-byte single `0x10` vs `>= 24`-byte `0x18` range retransmit requests, 21-byte `0x07` ping with `len == 0` firmware quirk handling, `0x8010` MAC vs GUID stream requests, `0x50` dynamic stream status/port assignment, `UInt16` LE CI-V framing supporting >255-byte spectrum packets, and `1364 + 556`-byte 20 ms TX PCM packetization).
   - `UDPStreamActor` & `NWDatagramSocket`: Pre-bound local UDP port reservation, deterministic `(localIPv4_low16 << 16) | localPort` endpoint IDs, `0x03 -> 0x04 -> 0x06` handshakes, `TxHistoryBuffer` with mandatory untracked `0x00` idle fallback on purged sequences (preventing radio sequence locks), and `RxSequenceTracker` bounded retransmission.

2. **Deterministic RS-BA1 Protocol Engine (`Sources/IcomProtocol/CIV`, `Sources/IcomProtocol/Engine`)**
   - `CIVCommandEngine`: Single-flight serialized CI-V bus actor with `CheckedContinuation` wakeup, 500 ms command retry, nested `FE FE` stream resynchronization, and zero busy-wait polling loops.
   - `RSBA1ClientActor`: Manages login (`0x80`/`0x60`), token acknowledgment/renewal/removal (`0x02`/`0x05`/`0x01`), 2-second CI-V silence watchdog (`0xC0` data-start recovery), 30-second audio stall watchdog, durable `RestoreStore` modulation/tune recovery, Low-Power/Powered/Auto antenna tuning, and an **actor-enforced PTT unlock gate (`isPTTArmed`)** with a 3-minute continuous transmit safety cutoff.

3. **Reactive iOS 27.2 Presentation & Audio (`Sources/IcomAudio`, `App`, `Shared`, `RadioActivity`)**
   - `AudioSessionController` & `IcomAudio`: Playback-first `.playback` receive audio (seamlessly surviving screen lock, background listening, and orientation/fold changes) that promotes to `.playAndRecord` only when **Arm voice** is enabled; lock-free SPSC `SampleRing`, 48 kHz resampling, `-12...+6 dB` software TX microphone gain with peak/clipping feedback, iOS 27.2 typed audio interruption/resumption handling, Bluetooth HFP/A2DP, and RX-only AirPlay routing.
   - `RecordingCoordinator` & `WAVRecorder`: 48 kHz mono PCM16 WAV recording with security-scoped Files/iCloud Drive folder bookmarks, Live Activity Lock Screen / Dynamic Island status, and Siri/App Shortcuts.
   - `RadioAppModel` & SwiftUI Views: Swift 6 `@Observable` / `@Bindable` adaptive UI supporting both the two-column iPhone Duo inner display and compact bottom-pinned outer/narrow layouts, with tap-to-edit `FrequencyDisplay` (unit-aware kHz/MHz/Hz parsing with per-radio bounds, grid-aligned repeat stepping, and direct step menu), configurable **Keep Screen Awake** in Connection Settings, and zero protocol logic in views.

## Safety & PTT Unlock Gate

Voice PTT is locked behind an explicit **Arm voice** unlock gate enforced in both `RadioAppModel` and `RSBA1ClientActor`:
- Hold-to-Talk and accessible VoiceOver/Switch Control transmit actions cannot key the radio while disarmed.
- Screen lock, app backgrounding, audio route changes, system audio interruptions, route-picker presentation, sheet transitions, 3-minute TX timeout, Emergency STOP, and session disconnect automatically disarm PTT.
- Original radio `DATA MOD` and `DATA OFF MOD` menu values are journaled atomically to disk before selecting `LAN`/`WLAN` and restored on disconnect or subsequent reconnect.

## Build & Test

Run the portable Swift 6 package test suites (`IcomProtocolTests` and `IcomAudioTests`) on macOS:

```sh
swift test
```

Build for the iOS 27.2 Simulator from the command line:

```sh
xcodebuild -project IcomRemote.xcodeproj -scheme IcomRemote \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  build
```

For physical iPhone installation, open `IcomRemote.xcodeproj` in Xcode 27.2, select your Apple Developer Team for both `IcomRemote` and `RadioActivity` targets (adjust `RADIO_APP_BUNDLE_ID` if needed), and run on a paired device with Developer Mode enabled.

## License & Attribution

Licensed under **GPL-3.0-or-later**; see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Protocol design and wire behavior credit **kappanhang** (Norbert Varga HA2NON, Akos Marton ES1AKOS, MIT) and **wfview** (Elliott H. Liggett W6EL, Phil E. Taylor M0VSE, GPL-3.0).
