# Icom Remote Next for iPhone

Native Swift 6 / iOS 27.2 remote radio client for the **Icom IC-7300MK2** and **IC-705**, implementing the Icom RS-BA1 three-lane UDP protocol. The protocol code is ported from **kappanhang** (Go, MIT) by way of a Python port, and its behavior was validated against **wfview**.

## Architecture

The codebase enforces strict Swift 6 concurrency (`SWIFT_STRICT_CONCURRENCY = complete`) across three decoupled layers:

1. **Minimal Transport & Framing (`Sources/IcomProtocol/Packets`, `Sources/IcomProtocol/Transport`)**
   - `RSBA1Packets` & `Passcode`: Wire layouts ported from `kappanhang` and validated against its captures and `wfview` (16-byte single `0x10` vs `>= 24`-byte `0x18` range retransmit requests, 21-byte `0x07` ping with `len == 0` firmware quirk handling, `0x8010` MAC vs GUID stream requests, `0x50` dynamic stream status/port assignment, `UInt16` LE CI-V framing supporting >255-byte spectrum packets, and `1364 + 556`-byte 20 ms TX PCM packetization).
   - `UDPStreamActor` & `NWDatagramSocket`: Pre-bound local UDP port reservation, deterministic `(localIPv4_low16 << 16) | localPort` endpoint IDs, `0x03 -> 0x04 -> 0x06` handshakes, `TxHistoryBuffer` with mandatory untracked `0x00` idle fallback on purged sequences (preventing radio sequence locks), and `RxSequenceTracker` bounded retransmission.

2. **Deterministic RS-BA1 Protocol Engine (`Sources/IcomProtocol/CIV`, `Sources/IcomProtocol/Engine`)**
   - `CIVCommandEngine`: Single-flight serialized CI-V bus actor with `CheckedContinuation` wakeup, 500 ms command retry, nested `FE FE` stream resynchronization, and zero busy-wait polling loops.
   - `RSBA1ClientActor`: Manages login (`0x80`/`0x60`), token acknowledgment/renewal/removal (`0x02`/`0x05`/`0x01`), 5-second CI-V silence watchdog (`0xC0` data-start recovery), 30-second audio stall watchdog, link-loss detection across all three streams (15 seconds, or 5 while transmitting), durable `RestoreStore` modulation/tune recovery, Low-Power/Powered/Auto antenna tuning, and an **actor-enforced PTT unlock gate (`isPTTArmed`)** with a 3-minute continuous transmit safety cutoff.

3. **Reactive iOS 27.2 Presentation & Audio (`Sources/IcomAudio`, `App`, `Shared`, `RadioActivity`)**
   - `AudioSessionController` & `IcomAudio`: Playback-first `.playback` receive audio (seamlessly surviving screen lock, background listening, and orientation/fold changes) that promotes to `.playAndRecord` only when **Arm voice** is enabled; lock-free SPSC `SampleRing` with an adjustable jitter buffer (100/250/500 ms), 48 kHz resampling, `-12...+6 dB` software TX microphone gain with peak/clipping feedback, iOS 27.2 typed audio interruption/resumption handling, Bluetooth HFP/A2DP, and RX-only AirPlay routing.
   - `RecordingCoordinator` & `WAVRecorder`: 48 kHz mono PCM16 WAV recording with security-scoped Files/iCloud Drive folder bookmarks, Live Activity Lock Screen / Dynamic Island status, and Siri/App Shortcuts.
   - `RadioAppModel` & SwiftUI Views: Swift 6 `@Observable` / `@Bindable` adaptive UI supporting both the two-column iPhone Duo inner display and compact bottom-pinned outer/narrow layouts, with a kHz `FrequencyDisplay` whose keypad, step buttons and Quick Tunes accept only frequencies the radio receives, configurable **Keep Screen Awake** in Connection Settings, and zero protocol logic in views.

## Safety & PTT Unlock Gate

Voice PTT is locked behind an explicit **Arm voice** unlock gate enforced in both `RadioAppModel` and `RSBA1ClientActor`:
- Hold-to-Talk and accessible VoiceOver/Switch Control transmit actions cannot key the radio while disarmed.
- Screen lock, app backgrounding, audio route changes, system audio interruptions, route-picker presentation, sheet transitions, 3-minute TX timeout, Emergency STOP, and session disconnect automatically disarm PTT.
- `DATA MOD` and `DATA OFF MOD` are switched to `LAN`/`WLAN` while connected. On disconnect they are set to the source chosen in Connection Settings, **MIC+USB** by default, rather than to whatever the radio used before. A journal on disk completes this at the next connect if the app was interrupted.
- Low-power tune settings (mode, filter, power) are journaled the same way and stay journaled until the radio confirms each one.
- Releasing or disarming PTT while key-down is still in flight always sends key-up. If key-up is not confirmed, the app keeps sending it and blocks further transmit.
- If the link drops, the app reconnects for up to 10 minutes with voice disarmed, and unkeys the radio first if it was left transmitting. Nothing can unkey a radio that is unreachable, so also set the radio's own **Time-Out Timer**.

## Network Use

RS-BA1 is not encrypted, and its login is only scrambled. Use the app on your own network or over a VPN such as Tailscale. Never forward ports 50001–50003 to the internet.

## Receive Coverage

| Radio | Receives |
| --- | --- |
| IC-7300MK2 | 0.030–74.800 MHz |
| IC-705 | 0.030–199.999999 MHz and 400–470 MHz |

These are Icom's published USA-version ranges; other versions can differ. They are defined in `RadioProfile.receiveRanges`.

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

Copyright © 2026 Jeff Randow. This project is dual-licensed by its copyright holder:

- **Source code:** GPL-3.0-or-later; see [LICENSE](LICENSE).
- **App Store builds published by the copyright holder:** Apple's [Standard EULA](https://www.apple.com/legal/internet-services/itunes/dev/stdeula/).

The App Store license covers only builds published by the copyright holder. It does not limit anyone's GPL rights in the source. Contributions are accepted only if the contributor agrees to both licenses.

Third-party notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The protocol implementation derives from **kappanhang** (Norbert Varga HA2NON, Akos Marton ES1AKOS, MIT). **wfview** (Elliott H. Liggett W6EL, Phil E. Taylor M0VSE, GPL-3.0) was used as a reference to validate behavior; no wfview code is included.
