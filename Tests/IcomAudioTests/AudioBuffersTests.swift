// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomAudio

@Suite("AudioBuffers")
struct AudioBuffersTests {
    @Test("SampleRing respects capacity and drops incoming writes on overflow")
    func sampleRingCapacityAndOverflow() {
        let ring = SampleRing(capacity: 4)
        #expect(ring.capacity == 4)
        #expect(ring.count == 0)

        #expect(ring.write(1.0))
        #expect(ring.write(2.0))
        #expect(ring.write(3.0))
        #expect(ring.write(4.0))
        #expect(ring.count == 4)

        // Buffer is full; incoming sample must be dropped and unread samples preserved.
        #expect(!ring.write(99.0))
        #expect(ring.count == 4)

        var output = [Float](repeating: -1, count: 4)
        let readCount = output.withUnsafeMutableBufferPointer { buffer in
            ring.read(into: buffer.baseAddress!, count: 4)
        }
        #expect(readCount == 4)
        #expect(output == [1.0, 2.0, 3.0, 4.0])
        #expect(ring.count == 0)
    }

    @Test("SampleRing fills underflow remainder with zero silence")
    func sampleRingUnderflowSilence() {
        let ring = SampleRing(capacity: 8)
        #expect(ring.write(0.25))
        #expect(ring.write(-0.5))

        var output = [Float](repeating: 42.0, count: 5)
        let readCount = output.withUnsafeMutableBufferPointer { buffer in
            ring.read(into: buffer.baseAddress!, count: 5)
        }
        #expect(readCount == 2)
        #expect(output == [0.25, -0.5, 0.0, 0.0, 0.0])
        #expect(ring.count == 0)
    }

    @Test("SampleRing preserves generation tags across wraparound and supports discardPending")
    func sampleRingGenerationTagsAndDiscard() {
        let ring = SampleRing(capacity: 4)
        #expect(ring.write(0.1, generation: 10))
        #expect(ring.write(0.2, generation: 10))
        #expect(ring.write(0.3, generation: 11))

        let firstBatch = ring.drainTagged(limit: 2)
        #expect(firstBatch.count == 2)
        #expect(firstBatch[0].sample == 0.1)
        #expect(firstBatch[0].generation == 10)
        #expect(firstBatch[1].sample == 0.2)
        #expect(firstBatch[1].generation == 10)

        // Write past wraparound.
        #expect(ring.write(0.4, generation: 12))
        #expect(ring.write(0.5, generation: 12))
        #expect(ring.write(0.6, generation: 13))
        #expect(ring.count == 4)

        ring.discardPending()
        #expect(ring.count == 0)
        #expect(ring.drainTagged(limit: 4).isEmpty)

        #expect(ring.write(0.7, generation: 99))
        let afterDiscard = ring.drainTagged(limit: 4)
        #expect(afterDiscard.count == 1)
        #expect(afterDiscard[0].sample == 0.7)
        #expect(afterDiscard[0].generation == 99)
    }

    @Test("PCM16Framer emits exact 1920-byte frames across partial appends and reset clears pending")
    func pcm16FramerExactFramingAndReset() {
        var framer = PCM16Framer()
        #expect(framer.samplesPerFrame == 960)

        let firstHalf = [Float](repeating: 0.5, count: 500)
        #expect(framer.append(firstHalf).isEmpty)

        let secondHalfPlusExtra = [Float](repeating: -0.5, count: 600)
        let frames = framer.append(secondHalfPlusExtra)
        #expect(frames.count == 1)
        #expect(frames[0].count == 1920)

        // Remaining 140 samples are discarded on reset.
        framer.reset()
        let nextAppend = [Float](repeating: 0.25, count: 900)
        #expect(framer.append(nextAppend).isEmpty)
    }

    @Test("PCM16Framer clamps NaN/Inf/out-of-range and round-trips through decode")
    func pcm16FramerClampingAndRoundTrip() {
        var framer = PCM16Framer(samplesPerFrame: 6)
        let input: [Float] = [
            0.0,
            0.5,
            -0.5,
            2.5,
            -Float.infinity,
            Float.nan
        ]

        let frames = framer.append(input)
        #expect(frames.count == 1)
        #expect(frames[0].count == 12)

        let decoded = PCM16Framer.decode(frames[0])
        #expect(decoded.count == 6)
        #expect(decoded[0] == 0.0)
        #expect(abs(decoded[1] - 0.5) < 0.0001)
        #expect(abs(decoded[2] - (-0.5)) < 0.0001)
        #expect(abs(decoded[3] - (32767.0 / 32768.0)) < 0.0001)
        #expect(decoded[4] == 0.0)
        #expect(decoded[5] == 0.0)

        // Odd byte count returns empty array.
        #expect(PCM16Framer.decode(Data([0x00, 0x01, 0x02])).isEmpty)
        #expect(PCM16Framer.decode(Data()).isEmpty)
    }
}
