// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

/// Compact frequency readout (tap to type a value), − / + repeat-step buttons,
/// tuning-step menu, and VFO/Split/Repeater badge.
struct FrequencyDisplay: View {
    @Bindable var model: RadioAppModel
    let isCompact: Bool
    let onShowVFO: () -> Void

    @State private var isEditing = false
    @State private var text = ""
    @State private var parseFailed = false
    @State private var stepCount = 0
    @FocusState private var fieldFocused: Bool
    @ScaledMetric private var digitSize: CGFloat

    init(model: RadioAppModel, isCompact: Bool = false, onShowVFO: @escaping () -> Void) {
        self.model = model
        self.isCompact = isCompact
        self.onShowVFO = onShowVFO
        _digitSize = ScaledMetric(wrappedValue: isCompact ? 28 : 32, relativeTo: .title)
    }

    private var enabled: Bool {
        model.state.phase.hasOpenSession
    }

    private var frequencyHz: UInt64 {
        model.displayedFrequencyHz
    }

    private var canStep: Bool {
        enabled && frequencyHz > 0
    }

    private var rangeText: String {
        let profile = model.savedConnection.profile
        return FrequencyInput.rangeText(minHz: profile.minFrequencyHz, maxHz: profile.maxFrequencyHz)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 8 : 10) {
            if isEditing {
                editor
            } else {
                readout
            }
            stepAndVFORow
        }
        .sensoryFeedback(.selection, trigger: stepCount)
        .onChange(of: enabled) { _, isEnabled in
            if !isEnabled && isEditing {
                endEditing()
            }
        }
    }

    private var readout: some View {
        let displayText = frequencyHz > 0 ? FrequencyInput.displayKHz(frequencyHz) : "—"
        return Button(action: beginEditing) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(displayText)
                    .font(.system(size: digitSize, weight: .bold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())

                Text("kHz")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                if let unsupported = model.state.unsupportedModeCode {
                    Text(RadioMode.displayName(forCIVCode: unsupported))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.orange)
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(frequencyHz > 0 ? "Frequency \(displayText) kilohertz" : "Frequency unavailable")
        .accessibilityHint(enabled ? "Double-tap to type a frequency" : "")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Frequency in kHz", text: $text)
                    .keyboardType(.decimalPad)
                    .font(.system(.title3, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(commit)
                    .onAppear {
                        Task { @MainActor in fieldFocused = true }
                    }

                Button("Cancel", action: endEditing)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button("Set", action: commit)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            if parseFailed {
                Text("Enter \(rangeText), e.g. 7074.5 or 7.074 MHz.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var stepAndVFORow: some View {
        let buttonHeight: CGFloat = isCompact ? 22 : 26
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    model.stepFrequency(direction: -1)
                    stepCount += 1
                } label: {
                    Image(systemName: "minus")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 30, height: buttonHeight)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .foregroundStyle(canStep ? .primary : .secondary)
                .controlSize(.small)
                .buttonRepeatBehavior(.enabled)
                .disabled(!canStep)
                .accessibilityLabel("Down \(model.tuningStep.label)")

                Menu {
                    Picker("Tuning step", selection: $model.tuningStep) {
                        ForEach(TuningStep.allCases) { step in
                            Text(step.label).tag(step)
                        }
                    }
                } label: {
                    Label(model.tuningStep.label, systemImage: "ruler")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .frame(minWidth: 74, minHeight: buttonHeight)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .foregroundStyle(.primary)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Tuning step \(model.tuningStep.label)")

                Button {
                    model.stepFrequency(direction: 1)
                    stepCount += 1
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 30, height: buttonHeight)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .foregroundStyle(canStep ? .primary : .secondary)
                .controlSize(.small)
                .buttonRepeatBehavior(.enabled)
                .disabled(!canStep)
                .accessibilityLabel("Up \(model.tuningStep.label)")
            }

            Spacer(minLength: 8)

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

    private func beginEditing() {
        text = ""
        parseFailed = false
        isEditing = true
    }

    private func endEditing() {
        fieldFocused = false
        isEditing = false
        parseFailed = false
    }

    private func commit() {
        let profile = model.savedConnection.profile
        guard let hz = FrequencyInput.parseUserInput(
            text,
            minHz: profile.minFrequencyHz,
            maxHz: profile.maxFrequencyHz
        ) else {
            parseFailed = true
            return
        }
        endEditing()
        Task { await model.setFrequencyHz(hz) }
    }
}
