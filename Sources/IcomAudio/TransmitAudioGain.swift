// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Output of applying transmit microphone gain to an audio buffer.
public struct TransmitAudioGainResult: Equatable, Sendable {
    public let samples: [Float]
    public let peak: Float
    public let clipped: Bool

    public init(samples: [Float], peak: Float, clipped: Bool) {
        self.samples = samples
        self.peak = peak
        self.clipped = clipped
    }
}

/// Applies bounded dB gain (`-12...6 dB`) to transmit microphone samples with clipping detection.
public struct TransmitAudioGain: Equatable, Sendable {
    public static let minDecibels: Double = -12.0
    public static let maxDecibels: Double = 6.0

    public let decibels: Double
    public let linearGain: Float

    public init(decibels: Double = 0.0) {
        if decibels.isFinite {
            self.decibels = min(max(decibels, Self.minDecibels), Self.maxDecibels)
        } else {
            self.decibels = 0.0
        }
        self.linearGain = self.decibels == 0 ? 1.0 : Float(pow(10.0, self.decibels / 20.0))
    }

    /// Scales, clamps, and measures peak/clipping over an input sample buffer.
    public func process(_ input: [Float]) -> TransmitAudioGainResult {
        var output: [Float] = []
        output.reserveCapacity(input.count)

        var peak: Float = 0
        var clipped = false

        for sample in input {
            let finite: Float = sample.isFinite ? sample : 0
            let scaled: Float = linearGain == 1.0 ? finite : finite * linearGain

            if abs(finite) >= 0.999 || abs(scaled) > 1.0 {
                clipped = true
            }

            let clamped = min(max(scaled, -1.0), 1.0)
            let magnitude = abs(clamped)
            if magnitude > peak {
                peak = magnitude
            }
            output.append(clamped)
        }

        return TransmitAudioGainResult(samples: output, peak: peak, clipped: clipped)
    }
}
