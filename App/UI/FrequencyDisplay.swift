// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

/// kHz readout between − / + step buttons. Tapping it opens a keypad limited to what the
/// radio can receive. The tuning step, filter width and VFO/Split/Repeater badge sit below.
struct FrequencyDisplay: View {
    @Bindable var model: RadioAppModel
    let isCompact: Bool
    let onShowVFO: () -> Void

    @State private var showsKeypad = false
    @State private var stepCount = 0
    @Environment(\.theme) private var theme
    @ScaledMetric private var digitSize: CGFloat

    init(model: RadioAppModel, isCompact: Bool = false, onShowVFO: @escaping () -> Void) {
        self.model = model
        self.isCompact = isCompact
        self.onShowVFO = onShowVFO
        _digitSize = ScaledMetric(wrappedValue: isCompact ? 44 : 48, relativeTo: .largeTitle)
    }

    private var enabled: Bool { model.state.phase.hasOpenSession }
    private var frequencyHz: UInt64 { model.displayedFrequencyHz }
    private var canStep: Bool { enabled && frequencyHz > 0 }

    var body: some View {
        VStack(spacing: isCompact ? 5 : 7) {
            HStack(spacing: 10) {
                stepButton("minus", direction: -1)
                readout
                stepButton("plus", direction: 1)
            }
            HStack(spacing: 8) {
                stepMenu
                Spacer(minLength: 0)
                widthLabel
                Spacer(minLength: 0)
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
            Text(frequencyHz > 0 ? FrequencyInput.displayKHz(frequencyHz) : "—")
                .font(.system(size: digitSize, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.numericText())
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(
            frequencyHz > 0 ? "Frequency \(FrequencyInput.kilohertz(frequencyHz)) kilohertz" : "Frequency unavailable"
        )
        .accessibilityHint(enabled ? "Opens a keypad" : "")
        .popover(isPresented: $showsKeypad) {
            FrequencyKeypad(profile: model.radioProfile) { hz in
                showsKeypad = false
                Task { await model.setFrequencyHz(hz) }
            }
            .themed(theme)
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
                .frame(width: 28, height: 34)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
        .foregroundStyle(canStep ? .primary : .secondary)
        .buttonRepeatBehavior(.enabled)
        .disabled(!canStep)
        .accessibilityLabel("\(direction > 0 ? "Up" : "Down") \(model.tuningStep.label)")
    }

    /// The passband of the selected filter, after the mode's name if the picker can't show it.
    private var widthLabel: some View {
        HStack(spacing: 5) {
            if let unsupported = model.state.unsupportedModeCode {
                Text(RadioMode.displayName(forCIVCode: unsupported))
                    .fontWeight(.bold)
                    .foregroundStyle(.orange)
            }
            Text("Width " + ((enabled ? model.state.filterWidthText : nil) ?? "—"))
                .monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Filter width")
        .accessibilityValue(model.state.filterWidthText ?? "Unknown")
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
                .labelStyle(.titleOnly)
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle())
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
        .buttonStyle(ChipStyle(isOn: model.state.hasNonDefaultVFOSplitOrTone, onColor: .orange))
        .fixedSize(horizontal: true, vertical: false)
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
    @Environment(\.theme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.medium))
            .foregroundStyle(isProminent ? theme.accentText : theme.text)
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                isProminent ? theme.accent : theme.control,
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.35 : configuration.isPressed ? 0.6 : 1)
    }
}
