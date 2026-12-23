// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

/// MHz readout between − / + step buttons. Tapping it opens a keypad limited to what the
/// radio can receive. The tuning step and VFO/Split/Repeater badge sit below.
struct FrequencyDisplay: View {
    @Bindable var model: RadioAppModel
    let isCompact: Bool
    let onShowVFO: () -> Void

    @State private var showsKeypad = false
    @State private var stepCount = 0
    @ScaledMetric private var digitSize: CGFloat

    init(model: RadioAppModel, isCompact: Bool = false, onShowVFO: @escaping () -> Void) {
        self.model = model
        self.isCompact = isCompact
        self.onShowVFO = onShowVFO
        _digitSize = ScaledMetric(wrappedValue: isCompact ? 34 : 40, relativeTo: .largeTitle)
    }

    private var enabled: Bool { model.state.phase.hasOpenSession }
    private var frequencyHz: UInt64 { model.displayedFrequencyHz }
    private var canStep: Bool { enabled && frequencyHz > 0 }

    var body: some View {
        VStack(spacing: isCompact ? 6 : 10) {
            HStack(spacing: 10) {
                stepButton("minus", direction: -1)
                readout
                stepButton("plus", direction: 1)
            }
            HStack(spacing: 8) {
                stepMenu
                if let unsupported = model.state.unsupportedModeCode {
                    Text(RadioMode.displayName(forCIVCode: unsupported))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 8)
                vfoButton
            }
        }
        .sensoryFeedback(.selection, trigger: stepCount)
        .onChange(of: enabled) { _, isEnabled in
            if !isEnabled { showsKeypad = false }
        }
    }

    private var readout: some View {
        Button { showsKeypad = true } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(frequencyHz > 0 ? FrequencyInput.displayMHz(frequencyHz) : "—")
                    .font(.system(size: digitSize, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                Text("MHz")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(
            frequencyHz > 0 ? "Frequency \(FrequencyInput.megahertz(frequencyHz)) megahertz" : "Frequency unavailable"
        )
        .accessibilityHint(enabled ? "Opens a keypad" : "")
        .popover(isPresented: $showsKeypad) {
            FrequencyKeypad(profile: model.radioProfile) { hz in
                showsKeypad = false
                Task { await model.setFrequencyHz(hz) }
            }
            .presentationCompactAdaptation(.popover)
        }
    }

    private func stepButton(_ symbol: String, direction: Int) -> some View {
        Button {
            model.stepFrequency(direction: direction)
            stepCount += 1
        } label: {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
        .foregroundStyle(canStep ? .primary : .secondary)
        .buttonRepeatBehavior(.enabled)
        .disabled(!canStep)
        .accessibilityLabel("\(direction > 0 ? "Up" : "Down") \(model.tuningStep.label)")
    }

    private var stepMenu: some View {
        Menu {
            Picker("Tuning step", selection: $model.tuningStep) {
                ForEach(TuningStep.allCases) { step in
                    Text(step.label).tag(step)
                }
            }
        } label: {
            Label("Step \(model.tuningStep.label)", systemImage: "ruler")
                .font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
        .foregroundStyle(.primary)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Tuning step \(model.tuningStep.label)")
    }

    private var vfoButton: some View {
        Button(action: onShowVFO) {
            HStack(spacing: 4) {
                Text(model.state.vfoSummaryBadge)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .tint(model.state.hasNonDefaultVFOSplitOrTone ? .orange : .secondary.opacity(0.25))
        .foregroundStyle(model.state.hasNonDefaultVFOSplitOrTone ? .white : .primary)
        .disabled(!enabled)
        .accessibilityLabel("VFO, Split, and Repeater")
    }
}

/// A keypad in a popover, so the system keyboard never covers the radio. The kHz and MHz
/// keys enable only when the entry, read in that unit, is a frequency the radio receives.
private struct FrequencyKeypad: View {
    let profile: RadioProfile
    let onTune: (UInt64) -> Void
    @State private var text = ""

    private var asKHz: UInt64? { receivable(FrequencyInput.hertz(fromKHz: text)) }
    private var asMHz: UInt64? { receivable(FrequencyInput.hertz(fromMHz: text)) }

    private func receivable(_ hz: UInt64?) -> UInt64? {
        hz.flatMap { profile.canReceive($0) ? $0 : nil }
    }

    var body: some View {
        VStack(spacing: 8) {
            Text(text.isEmpty ? "Frequency" : text)
                .font(.system(.title, design: .monospaced).weight(.medium))
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 8)

            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(["123", "456", "789"], id: \.self) { row in
                    GridRow {
                        ForEach(Array(row), id: \.self) { key(String($0)) }
                    }
                }
                GridRow {
                    key(".")
                        .disabled(text.contains("."))
                        .accessibilityLabel("Decimal point")
                    key("0")
                    Button { text = String(text.dropLast()) } label: {
                        Image(systemName: "delete.left")
                    }
                    .buttonStyle(KeypadKeyStyle())
                    .disabled(text.isEmpty)
                    .accessibilityLabel("Delete")
                }
            }

            HStack(spacing: 6) {
                enter("kHz", hz: asKHz)
                enter("MHz", hz: asMHz)
            }

            Text("Receives \(profile.receiveRangeText)")
                .font(.caption2)
                .foregroundStyle(!text.isEmpty && asKHz == nil && asMHz == nil ? .red : .secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 240)
    }

    private func key(_ character: String) -> some View {
        Button(character) {
            if text.count < 11 { text += character }
        }
        .buttonStyle(KeypadKeyStyle())
    }

    private func enter(_ unit: String, hz: UInt64?) -> some View {
        Button(unit) {
            if let hz { onTune(hz) }
        }
        .buttonStyle(KeypadKeyStyle(isProminent: true))
        .disabled(hz == nil)
        .accessibilityLabel(unit == "kHz" ? "Tune in kilohertz" : "Tune in megahertz")
    }
}

private struct KeypadKeyStyle: ButtonStyle {
    var isProminent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.medium))
            .foregroundStyle(isProminent ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                isProminent ? Color.accentColor : Color.secondary.opacity(0.18),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.35 : configuration.isPressed ? 0.6 : 1)
    }
}
