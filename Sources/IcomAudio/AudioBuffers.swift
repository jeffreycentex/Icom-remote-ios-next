// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Synchronization

/// Lock-free single-producer / single-consumer ring buffer for audio samples and generation tags.
public final class SampleRing: @unchecked Sendable {
    public let capacity: Int

    private let samples: UnsafeMutablePointer<Float>
    private let generations: UnsafeMutablePointer<UInt64>
    private let written = Atomic<UInt64>(0)
    private let consumed = Atomic<UInt64>(0)
    /// Samples before this position are to be skipped. Only the consumer moves `consumed`,
    /// so discarding from another thread can never rewind a read in progress.
    private let discardBefore = Atomic<UInt64>(0)
    private let targetSamples = Atomic<Int>(0)
    private let maximumSamples = Atomic<Int>(Int.max)
    private var isPrimed = false // consumer thread only

    public init(capacity: Int) {
        let resolvedCapacity = max(1, capacity)
        self.capacity = resolvedCapacity
        self.samples = UnsafeMutablePointer<Float>.allocate(capacity: resolvedCapacity)
        self.samples.initialize(repeating: 0, count: resolvedCapacity)
        self.generations = UnsafeMutablePointer<UInt64>.allocate(capacity: resolvedCapacity)
        self.generations.initialize(repeating: 0, count: resolvedCapacity)
    }

    deinit {
        samples.deinitialize(count: capacity)
        samples.deallocate()
        generations.deinitialize(count: capacity)
        generations.deallocate()
    }

    /// Number of unread samples currently buffered.
    public var count: Int {
        let c = max(consumed.load(ordering: .acquiring), discardBefore.load(ordering: .acquiring))
        let w = written.load(ordering: .acquiring)
        let delta = w &- c
        return min(capacity, Int(min(delta, UInt64(capacity))))
    }

    /// Appends a sample if space is available; drops incoming samples when full.
    @discardableResult
    public func write(_ value: Float, generation: UInt64 = 0) -> Bool {
        let w = written.load(ordering: .relaxed)
        let c = consumed.load(ordering: .acquiring)
        if w &- c >= UInt64(capacity) {
            return false
        }

        let index = Int(w % UInt64(capacity))
        samples[index] = value
        generations[index] = generation
        written.store(w &+ 1, ordering: .releasing)
        return true
    }

    /// Reads up to `count` samples without allocating and zero-fills any underflow tail.
    @discardableResult
    public func read(into output: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }

        let c = applyDiscard()
        let w = written.load(ordering: .acquiring)
        let available = Int(min(w &- c, UInt64(capacity)))
        let toRead = min(count, available)

        for i in 0..<toRead {
            let index = Int((c &+ UInt64(i)) % UInt64(capacity))
            output[i] = samples[index]
        }

        if toRead > 0 {
            consumed.store(c &+ UInt64(toRead), ordering: .releasing)
        }

        for i in toRead..<count {
            output[i] = 0
        }

        return toRead
    }

    /// Drains up to `limit` samples along with their generation tags.
    public func drainTagged(limit: Int) -> [(sample: Float, generation: UInt64)] {
        guard limit > 0 else { return [] }

        let c = applyDiscard()
        let w = written.load(ordering: .acquiring)
        let available = Int(min(w &- c, UInt64(capacity)))
        let toRead = min(limit, available)
        guard toRead > 0 else { return [] }

        var result: [(sample: Float, generation: UInt64)] = []
        result.reserveCapacity(toRead)

        for i in 0..<toRead {
            let index = Int((c &+ UInt64(i)) % UInt64(capacity))
            result.append((sample: samples[index], generation: generations[index]))
        }

        consumed.store(c &+ UInt64(toRead), ordering: .releasing)
        return result
    }

    /// Discards all currently unread samples. Safe from any thread; takes effect at the next read.
    public func discardPending() {
        discardBefore.store(written.load(ordering: .acquiring), ordering: .releasing)
    }

    /// Consumer side: skips discarded samples and returns the read position.
    private func applyDiscard() -> UInt64 {
        let c = consumed.load(ordering: .relaxed)
        let d = discardBefore.load(ordering: .acquiring)
        guard d > c else { return c }
        consumed.store(d, ordering: .releasing)
        isPrimed = false
        return d
    }

    /// Sets how much to queue before playing, and the backlog above which old audio is dropped.
    public func setJitterBuffer(target: Int, maximum: Int) {
        let resolvedTarget = min(max(0, target), capacity)
        targetSamples.store(resolvedTarget, ordering: .relaxed)
        maximumSamples.store(max(resolvedTarget, maximum), ordering: .relaxed)
    }

    /// Jitter-buffered `read`: plays silence until the target is queued, primes again after an
    /// underrun, and skips to the target when a burst or clock drift has built up latency.
    @discardableResult
    public func readBuffered(into output: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let target = max(targetSamples.load(ordering: .relaxed), min(count, capacity))
        let c = applyDiscard()
        let w = written.load(ordering: .acquiring)
        let available = Int(min(w &- c, UInt64(capacity)))

        if !isPrimed {
            guard available >= target else {
                output.update(repeating: 0, count: count)
                return 0
            }
            isPrimed = true
        }
        if available > max(target, maximumSamples.load(ordering: .relaxed)) {
            consumed.store(w &- UInt64(target), ordering: .releasing)
        }
        let readCount = read(into: output, count: count)
        if readCount < count { isPrimed = false }
        return readCount
    }
}

/// Decides when microphone capture must stop, given state updates that lag the PTT command.
///
/// Updates queued before key-down still say "not transmitting". Acting on them would cut the
/// microphone and leave the radio sending silence.
public struct TransmitCaptureGate: Sendable, Equatable {
    private enum Phase: Sendable { case idle, starting, transmitting }
    private var phase: Phase = .idle

    public init() {}

    public mutating func begin() { phase = .starting }
    public mutating func end() { phase = .idle }

    /// Returns true when capture should stop.
    public mutating func observe(isTransmitting: Bool) -> Bool {
        switch (phase, isTransmitting) {
        case (.starting, true):
            phase = .transmitting
            return false
        case (.starting, false), (.transmitting, true), (.idle, true):
            return false
        case (.transmitting, false), (.idle, false):
            phase = .idle
            return true
        }
    }
}

/// Frames floating-point audio samples into fixed-size 16-bit little-endian PCM packets.
public struct PCM16Framer: Sendable {
    public let samplesPerFrame: Int
    private var pending: [Int16] = []

    public init(samplesPerFrame: Int = 960) {
        let resolved = max(1, samplesPerFrame)
        self.samplesPerFrame = resolved
        self.pending.reserveCapacity(resolved)
    }

    /// Clears any buffered partial-frame samples.
    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
    }

    /// Appends float samples and emits complete `samplesPerFrame * 2`-byte PCM16 LE frames.
    public mutating func append(_ samples: [Float]) -> [Data] {
        guard !samples.isEmpty else { return [] }

        for sample in samples {
            let finite: Float = sample.isFinite ? sample : 0
            let clamped = min(max(finite, -1.0), 1.0)
            let quantized = Int16((clamped * 32767.0).rounded())
            pending.append(quantized)
        }

        var frames: [Data] = []
        var offset = 0
        while pending.count - offset >= samplesPerFrame {
            var frame = Data(capacity: samplesPerFrame * 2)
            for i in offset..<(offset + samplesPerFrame) {
                let bits = UInt16(bitPattern: pending[i])
                frame.append(UInt8(truncatingIfNeeded: bits))
                frame.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
            frames.append(frame)
            offset += samplesPerFrame
        }

        if offset > 0 {
            pending.removeFirst(offset)
        }

        return frames
    }

    /// Decodes little-endian 16-bit signed PCM bytes into normalized `Float` samples.
    public static func decode(_ data: Data) -> [Float] {
        guard !data.isEmpty, data.count % 2 == 0 else { return [] }

        var samples: [Float] = []
        samples.reserveCapacity(data.count / 2)

        var index = data.startIndex
        while index < data.endIndex {
            let nextIndex = data.index(after: index)
            let lo = UInt16(data[index])
            let hi = UInt16(data[nextIndex])
            let raw = Int16(bitPattern: lo | (hi << 8))
            samples.append(Float(raw) / 32768.0)
            index = data.index(after: nextIndex)
        }

        return samples
    }
}
