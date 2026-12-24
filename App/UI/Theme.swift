// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Color themes shared with the KiwiSDR client. "System" keeps the standard iOS look.
struct Theme: Identifiable, Equatable {
    let id: String
    let label: String
    /// nil follows the device.
    let isDark: Bool?
    let window: Color
    let card: Color
    let control: Color
    let text: Color
    let subtext: Color
    let accent: Color
    let accentText: Color

    static let system = Theme(id: "system", label: "System", isDark: nil, window: Color(.systemGroupedBackground),
                              card: Color(.secondarySystemGroupedBackground), control: Color(.tertiarySystemFill),
                              text: .primary, subtext: .secondary, accent: .accentColor, accentText: .white)

    static let all: [Theme] = [
        system,
        make("light", "Light", false, 0xf6f7f9, 0xffffff, 0xeef2f7, 0x172334, 0x64748b, 0x2563eb, 0xffffff),
        make("dark", "Dark", true, 0x0f172a, 0x181d25, 0x1e293b, 0xe2e8f0, 0x94a3b8, 0x3b82f6, 0xffffff),
        make("github_light", "GitHub Light", false, 0xeaeef2, 0xffffff, 0xeaeef2, 0x1f2328, 0x656d76, 0x0969da, 0xffffff),
        make("github_dark", "GitHub Dark", true, 0x0d1117, 0x161b22, 0x21262d, 0xe6edf3, 0x7d8590, 0x2f81f7, 0xffffff),
        make("catppuccin_latte", "Catppuccin Latte", false, 0xe6e9ef, 0xeff1f5, 0xdce0e8, 0x4c4f69, 0x6c6f85, 0x1e66f5, 0xeff1f5),
        make("catppuccin_mocha", "Catppuccin Mocha", true, 0x181825, 0x1e1e2e, 0x313244, 0xcdd6f4, 0xa6adc8, 0x89b4fa, 0x11111b),
        make("nord", "Nord", true, 0x2e3440, 0x3b4252, 0x434c5e, 0xeceff4, 0x9aa5b8, 0x88c0d0, 0x2e3440),
        make("dracula", "Dracula", true, 0x21222c, 0x282a36, 0x343746, 0xf8f8f2, 0xa3a7c2, 0xbd93f9, 0x21222c),
        make("one_dark", "One Dark", true, 0x21252b, 0x282c34, 0x3a404b, 0xabb2bf, 0x7f848e, 0x61afef, 0x21252b),
        make("monokai", "Monokai", true, 0x1e1f1c, 0x272822, 0x3e3d32, 0xf8f8f2, 0xa59f85, 0xa6e22e, 0x272822),
    ]

    static func named(_ id: String) -> Theme { all.first { $0.id == id } ?? system }

    private static func make(_ id: String, _ label: String, _ dark: Bool, _ window: Int, _ card: Int, _ control: Int,
                             _ text: Int, _ subtext: Int, _ accent: Int, _ accentText: Int) -> Theme {
        func c(_ hex: Int) -> Color {
            Color(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
        }
        return Theme(id: id, label: label, isDark: dark, window: c(window), card: c(card), control: c(control),
                     text: c(text), subtext: c(subtext), accent: c(accent), accentText: c(accentText))
    }
}

extension EnvironmentValues {
    @Entry var theme = Theme.system
}

extension View {
    func themed(_ theme: Theme) -> some View {
        foregroundStyle(theme.text, theme.subtext).themedSheet(theme)
    }

    /// For forms and lists, which style their own text.
    func themedSheet(_ theme: Theme) -> some View {
        environment(\.theme, theme)
            .tint(theme.accent)
            .preferredColorScheme(theme.isDark.map { $0 ? .dark : .light })
    }

    /// Grouped-style rounded card.
    func card(vertical: CGFloat = 12) -> some View { modifier(CardModifier(vertical: vertical)) }
}

private struct CardModifier: ViewModifier {
    let vertical: CGFloat
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, vertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// A compact on/off button. `onColor` overrides the theme accent for controls whose color carries
/// meaning, such as DATA or the preamp; those keep white text.
struct ChipStyle: ButtonStyle {
    var isOn = false
    var onColor: Color?
    var fillsWidth = false
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(isOn ? .semibold : .regular))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, fillsWidth ? 4 : 12)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 32)
            .foregroundStyle(isOn ? (onColor == nil ? theme.accentText : .white) : theme.text)
            .background(isOn ? (onColor ?? theme.accent) : theme.control, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}
