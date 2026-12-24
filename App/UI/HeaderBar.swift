// SPDX-License-Identifier: GPL-3.0-or-later
import IcomProtocol
import SwiftUI

/// Radio name and connection status (tap to switch radios), Connect, Recordings and Settings,
/// with any error on a dismissible line below.
struct HeaderBar: View {
    let model: RadioAppModel
    let onShowRecordings: () -> Void
    let onShowSettings: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                radioMenu
                Spacer(minLength: 4)
                if showsWake { wakeButton }
                connectButton
                iconButton("list.bullet.rectangle", label: "Recordings", action: onShowRecordings)
                iconButton("gearshape", label: "Settings", action: onShowSettings)
                    .overlay(alignment: .topTrailing) { errorBadge }
                    .accessibilityValue(model.unreadErrorCount > 0 ? "\(model.unreadErrorCount) unread errors" : "")
            }
            if let error = model.activeErrorBanner { errorBanner(error) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var radioName: String {
        let name = model.state.connectedRadioName
        return name.isEmpty ? model.savedConnection.displayTitle : name
    }

    private var radioMenu: some View {
        Menu {
            Section("Saved Radios") {
                ForEach(model.savedProfiles) { profile in
                    Button {
                        model.disarmForUIInteraction(reason: "Radio switched")
                        Task { await model.selectSavedProfile(profile, connectImmediately: true) }
                    } label: {
                        if profile.id == model.activeProfileID {
                            Label(profile.displayTitle, systemImage: "checkmark")
                        } else {
                            Text(profile.displayTitle)
                        }
                    }
                }
            }
            Button(model.savedProfiles.isEmpty ? "Add Radio in Settings…" : "Manage Radios…",
                   systemImage: "gearshape", action: onShowSettings)
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(phaseColor)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(radioName)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(theme.text)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(theme.subtext)
                    }
                    Text(model.headerStatusText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.subtext)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(radioName), \(model.headerStatusText)")
        .accessibilityHint("Switches between saved radios")
    }

    private var hasHost: Bool {
        !model.savedConnection.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showsWake: Bool {
        !model.isSessionActive && model.state.phase != .disconnecting && hasHost
    }

    private var wakeButton: some View {
        Button {
            Task { await model.wakeAndConnect() }
        } label: {
            Image(systemName: "power")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(.green)
        .accessibilityLabel("Wake Radio and Connect")
    }

    private var connectButton: some View {
        let title = if model.state.phase == .disconnecting { "Disconnecting…" }
            else if model.state.phase.hasOpenSession { "Disconnect" }
            else if model.isConnecting { "Cancel" }
            else { "Connect" }
        return Button {
            if model.isSessionActive {
                Task { await model.disconnect() }
            } else if hasHost {
                Task { await model.connect() }
            } else {
                onShowSettings()
            }
        } label: {
            Text(title)
                .foregroundStyle(model.isSessionActive ? .white : theme.accentText)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(model.isSessionActive ? .red : theme.accent)
        .fixedSize()
        .disabled(model.state.phase == .disconnecting)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(theme.text)
                .frame(width: 34, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var errorBadge: some View {
        if model.unreadErrorCount > 0 {
            Text(model.unreadErrorCount > 99 ? "99+" : "\(model.unreadErrorCount)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(.red, in: Capsule())
                .offset(x: 3, y: -1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Button {
            model.clearErrorBanner()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.caption)
            .foregroundStyle(.red)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Error: \(message)")
        .accessibilityHint("Dismisses this message")
    }

    private var phaseColor: Color {
        switch model.state.phase {
        case .ready: .green
        case .transmitting: .red
        case .tuning, .connecting, .disconnecting: .orange
        case .failed: model.isConnecting ? .orange : .red
        case .disconnected: model.isConnecting ? .orange : .gray
        }
    }
}
