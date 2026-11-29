// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// W6EL / RS-BA1 credential obfuscation codec.
public enum Passcode {
    private static let substitutionTable: [UInt8] = [
        71, 93, 76, 66, 102, 32, 35, 70, 78, 87, 69, 61, 103, 118, 96, 65,
        98, 57, 89, 45, 104, 126, 124, 101, 125, 73, 41, 114, 115, 120, 33, 110,
        90, 94, 74, 62, 113, 44, 42, 84, 60, 58, 99, 79, 67, 117, 39, 121,
        91, 53, 112, 72, 107, 86, 111, 52, 50, 108, 48, 97, 109, 123, 47, 75,
        100, 56, 43, 46, 80, 64, 63, 85, 51, 55, 37, 119, 36, 38, 116, 106,
        40, 83, 77, 105, 34, 92, 68, 49, 54, 88, 59, 122, 81, 95, 82
    ]

    /// Encodes a printable-ASCII credential (up to 16 bytes) into a zero-padded 16-byte RS-BA1 passcode.
    public static func encode(_ text: String) throws -> Data {
        if let issue = RadioConnectionConfig.credentialValidationIssue(for: text) {
            throw RadioClientError.invalidCredentials(issue)
        }

        var out = Data(count: 16)
        let bytes = Array(text.utf8)
        let count = min(16, bytes.count)
        for i in 0..<count {
            var p = Int(bytes[i]) + i
            if p > 126 {
                p = 32 + p % 127
            }
            out[i] = substitutionTable[p - 32]
        }
        return out
    }
}
