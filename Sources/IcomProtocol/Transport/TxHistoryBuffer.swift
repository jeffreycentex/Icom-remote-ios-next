// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Bounded, monotonic-TTL history of outbound tracked RS-BA1 datagrams keyed by `UInt16` sequence number.
public struct TxHistoryBuffer: Sendable {
    private struct Entry: Sendable {
        let sequence: UInt16
        let packet: Data
        let recordedAt: ContinuousClock.Instant
        let generation: UInt64
    }

    private struct OrderItem: Sendable {
        let sequence: UInt16
        let generation: UInt64
    }

    public let maxEntries: Int
    public let maxAge: Duration

    private var entries: [UInt16: Entry] = [:]
    private var order: [OrderItem] = []
    private var orderHead: Int = 0
    private var nextGeneration: UInt64 = 0

    public init(maxEntries: Int = 500, maxAge: Duration = .seconds(10)) {
        self.maxEntries = maxEntries
        self.maxAge = maxAge
    }

    public mutating func record(
        sequence: UInt16,
        packet: Data,
        now: ContinuousClock.Instant = .now
    ) {
        purgeExpired(now: now)
        guard maxEntries > 0 else { return }

        nextGeneration &+= 1
        let entry = Entry(
            sequence: sequence,
            packet: packet,
            recordedAt: now,
            generation: nextGeneration
        )
        entries[sequence] = entry
        order.append(OrderItem(sequence: sequence, generation: nextGeneration))

        while entries.count > maxEntries {
            evictOldest()
        }
        compactOrderIfNeeded()
    }

    public mutating func packet(
        for sequence: UInt16,
        now: ContinuousClock.Instant = .now
    ) -> Data? {
        purgeExpired(now: now)
        return entries[sequence]?.packet
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        orderHead = 0
    }

    private mutating func purgeExpired(now: ContinuousClock.Instant) {
        while orderHead < order.count {
            let item = order[orderHead]
            guard let current = entries[item.sequence], current.generation == item.generation else {
                orderHead += 1
                continue
            }
            if current.recordedAt.duration(to: now) > maxAge {
                entries.removeValue(forKey: item.sequence)
                orderHead += 1
            } else {
                break
            }
        }
        compactOrderIfNeeded()
    }

    private mutating func evictOldest() {
        while orderHead < order.count {
            let item = order[orderHead]
            orderHead += 1
            if let current = entries[item.sequence], current.generation == item.generation {
                entries.removeValue(forKey: item.sequence)
                return
            }
        }
    }

    private mutating func compactOrderIfNeeded() {
        if orderHead > 256 && orderHead * 2 >= order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
    }
}
