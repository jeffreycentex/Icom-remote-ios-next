// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Piecewise-linear meter scaling matching Icom CI-V S-meter, PO, and SWR curves.
public enum MeterReadout {
    public static func signal(_ raw: Int) -> String {
        let clamped = min(max(raw, 0), 241)
        if clamped <= 120 {
            let sUnit = Int((Double(clamped) / 120.0 * 9.0).rounded())
            return "S\(sUnit)"
        }
        let overDB = (Double(clamped - 120) / 121.0) * 60.0
        let step = Int((overDB / 10.0).rounded()) * 10
        return step == 0 ? "S9" : "S9+\(step)"
    }

    public static func outputPercent(_ raw: Int) -> Double {
        if raw <= 0 { return 0 }
        if raw <= 143 { return Double(raw) / 143.0 * 50.0 }
        if raw <= 213 { return 50.0 + Double(raw - 143) / 70.0 * 50.0 }
        return 100.0
    }

    public static func swr(_ raw: Int) -> Double {
        if raw <= 0 { return 1.0 }
        if raw <= 48 { return 1.0 + Double(raw) / 48.0 * 0.5 }
        if raw <= 80 { return 1.5 + Double(raw - 48) / 32.0 * 0.5 }
        if raw <= 120 { return 2.0 + Double(raw - 80) / 40.0 * 1.0 }
        return 3.0
    }

    public static func swrText(_ raw: Int) -> String {
        raw > 120
            ? ">3.0:1"
            : String(format: "≈%.1f:1", locale: Locale(identifier: "en_US_POSIX"), swr(raw))
    }
}

/// IC-705 supply selection determining maximum available RF output power.
public enum IC705PowerSource: String, Codable, CaseIterable, Sendable {
    case external
    case battery

    public var title: String {
        self == .external ? "External 13.8 V" : "Battery"
    }
}

/// RF power wattage scaling and formatting per radio profile and operating mode.
public enum PowerReadout {
    public static func maximumWatts(
        profile: RadioProfile,
        mode: RadioMode,
        source: IC705PowerSource = .external
    ) -> Double {
        switch profile {
        case .ic7300mk2:
            return mode == .am ? 25.0 : 100.0
        case .ic705:
            switch source {
            case .external:
                return mode == .am ? 2.5 : 10.0
            case .battery:
                return mode == .am ? 1.25 : 5.0
            }
        }
    }

    public static func watts(percent: Double, maximum: Double) -> Double {
        let clampedPercent = min(max(percent, 0.0), 100.0)
        return (clampedPercent / 100.0) * max(0.0, maximum)
    }

    public static func text(_ watts: Double) -> String {
        guard watts.isFinite, watts >= 0 else { return "—" }
        var formatted = String(
            format: watts < 10.0 ? "%.2f" : "%.1f",
            locale: Locale(identifier: "en_US_POSIX"),
            watts
        )
        while formatted.last == "0" { formatted.removeLast() }
        if formatted.last == "." { formatted.removeLast() }
        return formatted + " W"
    }
}

/// Locale-tolerant exact frequency parser and formatter with 1 Hz resolution.
public enum FrequencyInput {
    private static let maxFrequencyHz: UInt64 = 1_300_000_000

    public static func hertz(fromKHz text: String) -> UInt64? {
        parseScaled(text, fractionalDigits: 3)
    }

    public static func hertz(fromMHz text: String) -> UInt64? {
        parseScaled(text, fractionalDigits: 6)
    }

    public static func kilohertz(_ hz: UInt64) -> String {
        formatScaled(hz, scale: 1_000, width: 3)
    }

    public static func megahertz(_ hz: UInt64) -> String {
        formatScaled(hz, scale: 1_000_000, width: 6)
    }

    private static func parseScaled(_ text: String, fractionalDigits: Int) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let separatorCount = trimmed.reduce(into: 0) { count, ch in
            if ch == "." || ch == "," { count += 1 }
        }
        guard separatorCount <= 1 else { return nil }

        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let wholeStr = parts[0]
        let fracStr = parts.count == 2 ? parts[1] : ""

        guard !wholeStr.isEmpty || !fracStr.isEmpty else { return nil }
        guard wholeStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              fracStr.allSatisfy({ $0.isASCII && $0.isNumber })
        else {
            return nil
        }

        if fracStr.count > fractionalDigits {
            let extra = fracStr.dropFirst(fractionalDigits)
            guard extra.allSatisfy({ $0 == "0" }) else { return nil }
        }

        let wholeValue: UInt64
        if wholeStr.isEmpty {
            wholeValue = 0
        } else {
            guard let parsed = UInt64(wholeStr) else { return nil }
            wholeValue = parsed
        }

        var scale: UInt64 = 1
        for _ in 0..<fractionalDigits {
            scale *= 10
        }

        let (scaledWhole, overflow1) = wholeValue.multipliedReportingOverflow(by: scale)
        guard !overflow1 else { return nil }

        let paddedFrac = String(fracStr.prefix(fractionalDigits))
            .padding(toLength: fractionalDigits, withPad: "0", startingAt: 0)
        let fracValue = UInt64(paddedFrac) ?? 0

        let (hz, overflow2) = scaledWhole.addingReportingOverflow(fracValue)
        guard !overflow2, hz > 0, hz <= maxFrequencyHz else { return nil }
        return hz
    }

    private static func formatScaled(_ hz: UInt64, scale: UInt64, width: Int) -> String {
        let whole = hz / scale
        let remainder = hz % scale
        if remainder == 0 {
            return String(whole)
        }
        var frac = String(remainder)
        if frac.count < width {
            frac = String(repeating: "0", count: width - frac.count) + frac
        }
        while frac.last == "0" {
            frac.removeLast()
        }
        return "\(whole).\(frac)"
    }
}
