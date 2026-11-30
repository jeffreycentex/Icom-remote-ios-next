// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A single decoded CI-V frame received from or sent to an Icom transceiver.
public struct CIVFrame: Equatable, Sendable {
    public let destination: UInt8
    public let source: UInt8
    public let payload: Data

    public init(destination: UInt8, source: UInt8, payload: Data) {
        precondition(!payload.isEmpty, "CIVFrame payload must not be empty")
        self.destination = destination
        self.source = source
        self.payload = payload
    }

    public var command: UInt8 {
        payload[payload.startIndex]
    }

    public var isAck: Bool {
        payload.count == 1 && command == 0xFB
    }

    public var isNak: Bool {
        payload.count == 1 && command == 0xFA
    }
}

/// Stateful stream defragmenter for CI-V byte streams with nested-preamble resync.
public struct CIVStreamDefragmenter: Sendable {
    private static let maxBufferBytes = 8192
    private static let retainBufferBytes = 4096
    private static let controllerAddress: UInt8 = 0xE0
    private static let broadcastAddress: UInt8 = 0x00
    private static let spectrumCommand: UInt8 = 0x27

    public var radioAddress: UInt8
    private var buffer = Data()

    public init(radioAddress: UInt8) {
        self.radioAddress = radioAddress
    }

    public mutating func feed(_ data: Data) -> [CIVFrame] {
        guard !data.isEmpty else { return [] }

        buffer.append(data)
        if buffer.count > Self.maxBufferBytes {
            buffer = Data(buffer.suffix(Self.retainBufferBytes))
        }

        var frames: [CIVFrame] = []

        while true {
            guard let preambleStart = findPreamble(in: buffer) else {
                // Retain a single trailing 0xFE in case the second preamble byte arrives next.
                if buffer.last == 0xFE {
                    buffer = Data([0xFE])
                } else {
                    buffer.removeAll(keepingCapacity: true)
                }
                break
            }

            if preambleStart > buffer.startIndex {
                buffer = Data(buffer[preambleStart...])
            }

            let base = buffer.startIndex
            var scan = base + 2
            var foundEnd = false
            var resyncIndex: Int?

            while scan < buffer.endIndex {
                let byte = buffer[scan]
                if byte == 0xFD {
                    let frameLength = scan - base + 1
                    if frameLength >= 6 {
                        let dst = buffer[base + 2]
                        let src = buffer[base + 3]
                        let payload = Data(buffer[(base + 4)..<scan])
                        let command = payload[payload.startIndex]
                        if src == radioAddress,
                           dst == Self.controllerAddress || dst == Self.broadcastAddress,
                           command != Self.spectrumCommand
                        {
                            frames.append(CIVFrame(destination: dst, source: src, payload: payload))
                        }
                    }
                    let nextStart = scan + 1
                    buffer = nextStart < buffer.endIndex ? Data(buffer[nextStart...]) : Data()
                    foundEnd = true
                    break
                } else if byte == 0xFE, scan + 1 < buffer.endIndex, buffer[scan + 1] == 0xFE {
                    resyncIndex = scan
                    break
                }
                scan += 1
            }

            if let resyncIndex {
                buffer = Data(buffer[resyncIndex...])
                continue
            }

            if !foundEnd {
                break
            }
        }

        return frames
    }

    private func findPreamble(in data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        let limit = data.endIndex - 1
        var index = data.startIndex
        while index < limit {
            if data[index] == 0xFE && data[index + 1] == 0xFE {
                return index
            }
            index += 1
        }
        return nil
    }
}

/// CI-V wire encoding and BCD conversion helpers.
public enum CIVCodec {
    public static func encode(
        command: [UInt8],
        radioAddress: UInt8,
        controllerAddress: UInt8 = 0xE0
    ) -> Data {
        var bytes = [UInt8]()
        bytes.reserveCapacity(command.count + 5)
        bytes.append(0xFE)
        bytes.append(0xFE)
        bytes.append(radioAddress)
        bytes.append(controllerAddress)
        bytes.append(contentsOf: command)
        bytes.append(0xFD)
        return Data(bytes)
    }

    public static func bcdByte(_ value: Int) -> UInt8 {
        precondition((0...99).contains(value), "BCD byte value must be in 0...99")
        return UInt8(((value / 10) << 4) | (value % 10))
    }

    public static func decodeBCDByte(_ byte: UInt8) -> Int? {
        let low = Int(byte & 0x0F)
        let high = Int(byte >> 4)
        guard low <= 9, high <= 9 else { return nil }
        return high * 10 + low
    }

    public static func encodeFrequencyHz(_ hz: UInt64) -> [UInt8] {
        var remaining = hz
        var result = [UInt8]()
        result.reserveCapacity(5)
        for _ in 0..<5 {
            let pair = Int(remaining % 100)
            result.append(bcdByte(pair))
            remaining /= 100
        }
        return result
    }

    public static func decodeFrequencyHz(_ bcdBytes: Data) -> UInt64? {
        guard bcdBytes.count == 5 else { return nil }
        var total: UInt64 = 0
        var multiplier: UInt64 = 1
        for byte in bcdBytes {
            guard let pair = decodeBCDByte(byte) else { return nil }
            total += UInt64(pair) * multiplier
            multiplier *= 100
        }
        return total
    }

    public static func encodeLevel0To255(_ level: UInt8) -> [UInt8] {
        let value = Int(level)
        return [bcdByte(value / 100), bcdByte(value % 100)]
    }

    public static func decodeLevel0To255(_ bcdBytes: Data) -> UInt8? {
        guard bcdBytes.count == 2 else { return nil }
        let idx = bcdBytes.startIndex
        guard let hundreds = decodeBCDByte(bcdBytes[idx]),
              let tensOnes = decodeBCDByte(bcdBytes[idx + 1])
        else {
            return nil
        }
        let value = hundreds * 100 + tensOnes
        guard value <= 255 else { return nil }
        return UInt8(value)
    }

    /// Encodes a CTCSS tone frequency in tenths of Hz (e.g. `885` for `88.5 Hz`, `1273` for `127.3 Hz`)
    /// into Icom's 3-byte BCD format (`00 <hundreds_tens> <ones_tenths>`) per `wfview` `encodeTone`.
    public static func encodeCTCSSTenths(_ tenthsHz: UInt16) -> [UInt8] {
        let clamped = Int(min(max(tenthsHz, 670), 2541))
        let hundredsTens = clamped / 100
        let onesTenths = clamped % 100
        return [0x00, bcdByte(hundredsTens), bcdByte(onesTenths)]
    }

    public static func decodeCTCSSTenths(_ bcdBytes: Data) -> UInt16? {
        guard bcdBytes.count >= 3 else { return nil }
        let idx = bcdBytes.startIndex
        guard let hundredsTens = decodeBCDByte(bcdBytes[idx + 1]),
              let onesTenths = decodeBCDByte(bcdBytes[idx + 2])
        else {
            return nil
        }
        let total = hundredsTens * 100 + onesTenths
        guard (600...2600).contains(total) else { return nil }
        return UInt16(total)
    }
}
