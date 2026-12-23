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
    public static let maxFrequencyHz: UInt64 = 1_300_000_000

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

    /// Fixed-format kHz readout with 3 decimals and thousands grouping:
    /// 10_000_000 Hz → "10,000.000", 7_074_500 Hz → "7,074.500".
    public static func displayKHz(_ hz: UInt64) -> String {
        let whole = hz / 1_000
        let fraction = hz % 1_000
        let fractionText = String(fraction)
        let paddedFraction = fractionText.count < 3
            ? String(repeating: "0", count: 3 - fractionText.count) + fractionText
            : fractionText
        return "\(groupThousands(whole)).\(paddedFraction)"
    }

    /// Fixed-format MHz readout with six decimals: 7_074_500 Hz → "7.074500".
    public static func displayMHz(_ hz: UInt64) -> String {
        let fraction = String(hz % 1_000_000)
        return "\(hz / 1_000_000)." + String(repeating: "0", count: 6 - fraction.count) + fraction
    }

    /// Compact range description in kHz, e.g. "30–74800 kHz".
    public static func rangeText(minHz: UInt64, maxHz: UInt64) -> String {
        "\(kilohertz(minHz))–\(kilohertz(maxHz)) kHz"
    }

    /// Moves to the next grid point of `step` in `direction` (+1 / −1).
    /// Off-grid values snap to the next grid point in that direction;
    /// on-grid values move one full step. Result is clamped to `minHz...maxHz`.
    public static func step(
        _ hz: UInt64,
        by step: TuningStep,
        direction: Int,
        minHz: UInt64,
        maxHz: UInt64
    ) -> UInt64 {
        let lower = min(minHz, maxHz)
        let upper = max(minHz, maxHz)
        let size = UInt64(max(1, step.rawValue))

        let target: UInt64
        if direction > 0 {
            let floored = (hz / size) * size
            let (next, overflow) = floored.addingReportingOverflow(size)
            target = overflow ? upper : next
        } else if direction < 0 {
            let remainder = hz % size
            let ceiled: UInt64
            if remainder == 0 {
                ceiled = hz
            } else {
                let (next, overflow) = hz.addingReportingOverflow(size - remainder)
                ceiled = overflow ? upper : next
            }
            target = ceiled > size ? (ceiled - size) : 0
        } else {
            target = hz
        }
        return min(max(target, lower), upper)
    }

    /// Parses flexible user frequency input: "7074", "7074.5", "7,074.5",
    /// "7.074 MHz", "7.074mhz", "7074 kHz", "7074000 Hz", plus comma-decimal
    /// locales ("7074,5" when `decimalSeparator == ","`).
    /// Returns whole Hz within `minHz...maxHz`, or `nil` if invalid or out of range.
    public static func parseUserInput(
        _ text: String,
        minHz: UInt64 = 1,
        maxHz: UInt64 = maxFrequencyHz,
        decimalSeparator: String = Locale.current.decimalSeparator ?? "."
    ) -> UInt64? {
        let lower = min(minHz, maxHz)
        let upper = max(minHz, maxHz)

        var body = normalizedDecimal(text, decimalSeparator: decimalSeparator)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let fractionalDigits: Int
        if body.hasSuffix("mhz") {
            fractionalDigits = 6
            body.removeLast(3)
        } else if body.hasSuffix("khz") {
            fractionalDigits = 3
            body.removeLast(3)
        } else if body.hasSuffix("hz") {
            fractionalDigits = 0
            body.removeLast(2)
        } else {
            fractionalDigits = 3
        }
        body = body.trimmingCharacters(in: .whitespaces)

        guard let hz = parsePlainDecimalToHz(body, fractionalDigits: fractionalDigits) else {
            return nil
        }
        guard hz >= lower, hz <= upper else { return nil }
        return hz
    }

    /// In comma-decimal locales, treat a lone comma (with no ".") as the decimal point.
    private static func normalizedDecimal(_ text: String, decimalSeparator: String) -> String {
        guard decimalSeparator == ",",
              !text.contains("."),
              text.filter({ $0 == "," }).count == 1 else {
            return text
        }
        return text.replacingOccurrences(of: ",", with: ".")
    }

    /// Parses an unsigned decimal with optional thousands commas ("7,074.5")
    /// into whole Hz, rounding half-away-from-zero if extra fractional digits exist.
    private static func parsePlainDecimalToHz(_ text: String, fractionalDigits: Int) -> UInt64? {
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }

        let integerPart = String(parts[0])
        let fractionPart = parts.count == 2 ? String(parts[1]) : ""

        guard fractionPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

        var integerDigits = integerPart
        if integerPart.contains(",") {
            let groups = integerPart.split(separator: ",", omittingEmptySubsequences: false)
            guard let first = groups.first, (1...3).contains(first.count) else { return nil }
            for group in groups.dropFirst() where group.count != 3 {
                return nil
            }
            integerDigits = groups.joined()
        }
        guard integerDigits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard !integerDigits.isEmpty || !fractionPart.isEmpty else { return nil }

        let wholeValue: UInt64
        if integerDigits.isEmpty {
            wholeValue = 0
        } else {
            guard let parsed = UInt64(integerDigits) else { return nil }
            wholeValue = parsed
        }

        var scale: UInt64 = 1
        for _ in 0..<fractionalDigits {
            scale *= 10
        }

        let (scaledWhole, overflow1) = wholeValue.multipliedReportingOverflow(by: scale)
        guard !overflow1 else { return nil }

        let fracPrefix = String(fractionPart.prefix(fractionalDigits))
        let paddedFrac = fracPrefix.padding(toLength: fractionalDigits, withPad: "0", startingAt: 0)
        let fracValue = fractionalDigits > 0 ? (UInt64(paddedFrac) ?? 0) : 0

        let roundUp: UInt64
        if fractionPart.count > fractionalDigits,
           let nextDigit = fractionPart.dropFirst(fractionalDigits).first,
           let digitVal = nextDigit.wholeNumberValue,
           digitVal >= 5 {
            roundUp = 1
        } else {
            roundUp = 0
        }

        let (sum1, overflow2) = scaledWhole.addingReportingOverflow(fracValue)
        guard !overflow2 else { return nil }
        let (hz, overflow3) = sum1.addingReportingOverflow(roundUp)
        guard !overflow3, hz > 0 else { return nil }
        return hz
    }

    private static func groupThousands(_ value: UInt64) -> String {
        let digits = Array(String(value))
        var result = ""
        for (index, digit) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 {
                result.append(",")
            }
            result.append(digit)
        }
        return result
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
