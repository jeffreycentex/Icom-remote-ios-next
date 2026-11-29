// SPDX-License-Identifier: GPL-3.0-or-later
import Testing
@testable import IcomAudio

@Test func audioModuleSampleRate() {
    #expect(IcomAudioModule.sampleRateHz == 48_000)
}
