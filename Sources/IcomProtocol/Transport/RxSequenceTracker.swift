// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Reorders inbound `type == 0x00` RS-BA1 datagrams, detects sequence gaps, and manages bounded retransmit retries.
public struct RxSequenceTracker: Sendable {
    private struct MissingEntry: Sendable {
        let detectedAt: ContinuousClock.Instant
        var retries: Int
    }

    public let holdDuration: Duration
    public let maxMissingJump: Int
    public let maxRetries: Int

    private static let backwardsResetThreshold = 20
    private static let maxRetransmitBatch = 10

    private var expectedSeq: UInt16?
    private var buffered: [UInt16: Data] = [:]
    private var missing: [UInt16: MissingEntry] = [:]
    private var consecutiveBackwardsCount = 0

    public init(
        holdDuration: Duration = .milliseconds(100),
        maxMissingJump: Int = 50,
        maxRetries: Int = 4
    ) {
        self.holdDuration = holdDuration
        self.maxMissingJump = maxMissingJump
        self.maxRetries = maxRetries
    }

    public mutating func ingest(
        sequence: UInt16,
        data: Data,
        now: ContinuousClock.Instant
    ) -> [Data] {
        guard let expected = expectedSeq else {
            expectedSeq = sequence &+ 1
            consecutiveBackwardsCount = 0
            return [data]
        }

        let distance = Self.signedDistance(from: expected, to: sequence)

        if distance < -maxMissingJump {
            // Sender restarted sequence numbering (e.g. stream reopen/re-handshake).
            return resync(to: sequence, data: data)
        }

        if distance < 0 {
            consecutiveBackwardsCount += 1
            if consecutiveBackwardsCount >= Self.backwardsResetThreshold {
                return resync(to: sequence, data: data)
            }
            return []
        }

        consecutiveBackwardsCount = 0

        if distance > maxMissingJump {
            return resync(to: sequence, data: data)
        }

        if distance == 0 {
            missing.removeValue(forKey: sequence)
            buffered.removeValue(forKey: sequence)
            var ready = [data]
            var nextSeq = sequence &+ 1
            drainBuffered(into: &ready, from: &nextSeq)
            expectedSeq = nextSeq
            return ready
        }

        // Duplicate of an already buffered out-of-order packet.
        if buffered[sequence] != nil {
            return []
        }

        // Record any newly discovered missing sequences between expected and sequence.
        for offset in 0..<distance {
            let candidate = expected &+ UInt16(truncatingIfNeeded: offset)
            if buffered[candidate] == nil && missing[candidate] == nil {
                missing[candidate] = MissingEntry(detectedAt: now, retries: 0)
            }
        }
        missing.removeValue(forKey: sequence)
        buffered[sequence] = data
        return []
    }

    public mutating func pollRetransmit(
        now: ContinuousClock.Instant,
        rtt: Duration
    ) -> (ready: [Data], missingToRequest: [UInt16]) {
        guard var expected = expectedSeq, !missing.isEmpty else {
            return ([], [])
        }

        let effectiveHold = max(holdDuration, rtt * 2)
        var ready: [Data] = []

        // First advance past any contiguous buffered packets or expired gaps at the head.
        while true {
            if let bufferedData = buffered.removeValue(forKey: expected) {
                ready.append(bufferedData)
                missing.removeValue(forKey: expected)
                expected &+= 1
            } else if let miss = missing[expected], shouldExpire(miss, now: now, effectiveHold: effectiveHold) {
                missing.removeValue(forKey: expected)
                expected &+= 1
            } else {
                break
            }
        }
        expectedSeq = expected

        // Collect up to 10 missing sequence numbers in modular sequence order that still have retries remaining.
        let orderedMissing = missing.keys.sorted { lhs, rhs in
            Self.signedDistance(from: expected, to: lhs) < Self.signedDistance(from: expected, to: rhs)
        }

        var missingToRequest: [UInt16] = []
        missingToRequest.reserveCapacity(min(Self.maxRetransmitBatch, orderedMissing.count))
        for seq in orderedMissing {
            guard missingToRequest.count < Self.maxRetransmitBatch else { break }
            guard var entry = missing[seq], entry.retries < maxRetries else { continue }
            entry.retries += 1
            missing[seq] = entry
            missingToRequest.append(seq)
        }

        return (ready, missingToRequest)
    }

    public mutating func reset() {
        expectedSeq = nil
        buffered.removeAll(keepingCapacity: false)
        missing.removeAll(keepingCapacity: false)
        consecutiveBackwardsCount = 0
    }

    private mutating func resync(to sequence: UInt16, data: Data) -> [Data] {
        buffered.removeAll(keepingCapacity: false)
        missing.removeAll(keepingCapacity: false)
        consecutiveBackwardsCount = 0
        expectedSeq = sequence &+ 1
        return [data]
    }

    private mutating func drainBuffered(into ready: inout [Data], from nextSeq: inout UInt16) {
        while let bufferedData = buffered.removeValue(forKey: nextSeq) {
            ready.append(bufferedData)
            missing.removeValue(forKey: nextSeq)
            nextSeq &+= 1
        }
    }

    private func shouldExpire(_ entry: MissingEntry, now: ContinuousClock.Instant, effectiveHold: Duration) -> Bool {
        entry.retries >= maxRetries && entry.detectedAt.duration(to: now) >= effectiveHold
    }

    @inline(__always)
    private static func signedDistance(from expected: UInt16, to incoming: UInt16) -> Int {
        Int(Int16(bitPattern: incoming &- expected))
    }
}
