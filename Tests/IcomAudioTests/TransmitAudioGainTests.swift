// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomAudio

@Suite("TransmitAudioGain")
struct TransmitAudioGainTests {
    @Test("0 dB unity gain produces bit-identical output for finite in-range samples")
    func unityGainIsByteIdentical() {
        let gain = TransmitAudioGain(decibels: 0.0)
        #expect(gain.decibels == 0.0)
        #expect(gain.linearGain == 1.0)

        let input: [Float] = [-0.875, -0.123456, 0.0, 0.25, 0.9]
        let result = gain.process(input)

        #expect(result.samples.count == input.count)
        for (actual, expected) in zip(result.samples, input) {
            #expect(actual.bitPattern == expected.bitPattern)
        }
        #expect(result.peak == 0.9)
        #expect(!result.clipped)
    }

    @Test("+6 dB and -12 dB scaling with output clamping")
    func positiveAndNegativeGainScaling() {
        let boost = TransmitAudioGain(decibels: 6.0)
        let boostResult = boost.process([0.25, -0.8, 0.0])
        let expectedBoost = Float(pow(10.0, 6.0 / 20.0))

        #expect(abs(boostResult.samples[0] - 0.25 * expectedBoost) < 1e-6)
        #expect(boostResult.samples[1] == -1.0)
        #expect(boostResult.samples[2] == 0.0)
        #expect(boostResult.peak == 1.0)
        #expect(boostResult.clipped)

        let cut = TransmitAudioGain(decibels: -12.0)
        let cutResult = cut.process([0.8, -0.4])
        let expectedCut = Float(pow(10.0, -12.0 / 20.0))

        #expect(abs(cutResult.samples[0] - 0.8 * expectedCut) < 1e-6)
        #expect(abs(cutResult.samples[1] - (-0.4 * expectedCut)) < 1e-6)
        #expect(abs(cutResult.peak - 0.8 * expectedCut) < 1e-6)
        #expect(!cutResult.clipped)
    }

    @Test("Saturated hardware input triggers clipped flag even under -6 dB attenuation")
    func saturatedInputDetectsClippingWhenAttenuated() {
        let gain = TransmitAudioGain(decibels: -6.0)
        let result = gain.process([0.9995, -0.5])

        #expect(result.clipped)
        #expect(result.samples[0] < 0.6)
        #expect(result.peak < 0.6)
    }

    @Test("Invalid dB settings and non-finite input samples are sanitized")
    func invalidSettingsAndNonFiniteSamples() {
        let nanGain = TransmitAudioGain(decibels: .nan)
        #expect(nanGain.decibels == 0.0)
        #expect(nanGain.linearGain == 1.0)

        let infGain = TransmitAudioGain(decibels: .infinity)
        #expect(infGain.decibels == 0.0)
        #expect(infGain.linearGain == 1.0)

        let tooHigh = TransmitAudioGain(decibels: 24.0)
        #expect(tooHigh.decibels == 6.0)

        let tooLow = TransmitAudioGain(decibels: -30.0)
        #expect(tooLow.decibels == -12.0)

        let processed = nanGain.process([.nan, .infinity, -.infinity, 0.5])
        #expect(processed.samples == [0.0, 0.0, 0.0, 0.5])
        #expect(processed.peak == 0.5)
        #expect(!processed.clipped)
    }
}
