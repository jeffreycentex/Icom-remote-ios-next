// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Shared RS-BA1 wire constants, ported from kappanhang and validated against wfview.
public enum RSBA1Constants {
    public static let controlSize = 0x10           // 16 bytes
    public static let watchdogSize = 0x14          // 20 bytes
    public static let pingSize = 0x15              // 21 bytes
    public static let civHeaderSize = 0x15         // 21 bytes
    public static let openCloseSize = 0x16         // 22 bytes
    public static let audioHeaderSize = 0x18       // 24 bytes
    public static let retransmitRangeSize = 0x18   // 24 bytes minimum for range/multi retransmit
    public static let tokenSize = 0x40             // 64 bytes
    public static let capabilitiesHeaderSize = 0x42 // 66 bytes
    public static let statusSize = 0x50            // 80 bytes
    public static let loginResponseSize = 0x60     // 96 bytes
    public static let radioCapSize = 0x66          // 102 bytes
    public static let loginSize = 0x80             // 128 bytes
    public static let connInfoSize = 0x90          // 144 bytes

    // Outer packet types (offset 0x04, UInt16 LE)
    public static let pktTypeData: UInt16 = 0x0000
    public static let pktTypeRetransmit: UInt16 = 0x0001
    public static let pktTypeAreYouThere: UInt16 = 0x0003
    public static let pktTypeIAmHere: UInt16 = 0x0004
    public static let pktTypeDisconnect: UInt16 = 0x0005
    public static let pktTypeAreYouReady: UInt16 = 0x0006
    public static let pktTypePing: UInt16 = 0x0007

    // Control requesttype (offset 0x15, UInt8)
    public static let tokenRemoveMagic: UInt8 = 0x01
    public static let tokenAckMagic: UInt8 = 0x02
    public static let streamRequestMagic: UInt8 = 0x03
    public static let tokenRenewMagic: UInt8 = 0x05

    // Audio split constants (kappanhang audiostream.go; validated against wfview)
    public static let txPCMFrameBytes = 1920       // 20 ms @ 48 kHz mono Int16LE (960 samples)
    public static let maxAudioPayloadBytes = 1364  // Part 1 = 1364 bytes, Part 2 = 556 bytes

    /// Deterministic local endpoint ID per kappanhang streamcommon.go, validated against wfview:
    /// `(localIPv4_low16 << 16) | localPort`
    public static func makeLocalSID(ipv4: UInt32, port: UInt16) -> UInt32 {
        ((ipv4 & 0xFFFF) << 16) | UInt32(port)
    }
}

public extension Data {
    @inline(__always)
    func readU8(at offset: Int) -> UInt8 {
        self[startIndex + offset]
    }

    @inline(__always)
    func readU16LE(at offset: Int) -> UInt16 {
        UInt16(readU8(at: offset)) | (UInt16(readU8(at: offset + 1)) << 8)
    }

    @inline(__always)
    func readU16BE(at offset: Int) -> UInt16 {
        (UInt16(readU8(at: offset)) << 8) | UInt16(readU8(at: offset + 1))
    }

    @inline(__always)
    func readU32LE(at offset: Int) -> UInt32 {
        UInt32(readU16LE(at: offset)) | (UInt32(readU16LE(at: offset + 2)) << 16)
    }

    @inline(__always)
    func readU32BE(at offset: Int) -> UInt32 {
        (UInt32(readU16BE(at: offset)) << 16) | UInt32(readU16BE(at: offset + 2))
    }

    @inline(__always)
    mutating func writeU8(_ value: UInt8, at offset: Int) {
        self[startIndex + offset] = value
    }

    @inline(__always)
    mutating func writeU16LE(_ value: UInt16, at offset: Int) {
        self[startIndex + offset] = UInt8(truncatingIfNeeded: value)
        self[startIndex + offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    @inline(__always)
    mutating func writeU16BE(_ value: UInt16, at offset: Int) {
        self[startIndex + offset] = UInt8(truncatingIfNeeded: value >> 8)
        self[startIndex + offset + 1] = UInt8(truncatingIfNeeded: value)
    }

    @inline(__always)
    mutating func writeU32LE(_ value: UInt32, at offset: Int) {
        writeU16LE(UInt16(truncatingIfNeeded: value), at: offset)
        writeU16LE(UInt16(truncatingIfNeeded: value >> 16), at: offset + 2)
    }

    @inline(__always)
    mutating func writeU32BE(_ value: UInt32, at offset: Int) {
        writeU16BE(UInt16(truncatingIfNeeded: value >> 16), at: offset)
        writeU16BE(UInt16(truncatingIfNeeded: value), at: offset + 2)
    }

    @inline(__always)
    mutating func writeBytes(_ bytes: some Collection<UInt8>, at offset: Int) {
        var idx = startIndex + offset
        for b in bytes {
            self[idx] = b
            idx += 1
        }
    }

    func readNullTerminatedASCII(in range: Range<Int>) -> String {
        let clampedEnd = Swift.min(range.upperBound, count)
        guard range.lowerBound < clampedEnd else { return "" }
        let slice = self[(startIndex + range.lowerBound)..<(startIndex + clampedEnd)]
        let prefix = slice.prefix { $0 != 0 }
        return String(decoding: prefix, as: UTF8.self)
    }
}
