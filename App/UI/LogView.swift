// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Session events, newest first. Opening it clears the unread error count.
struct LogView: View {
    let model: RadioAppModel

    var body: some View {
        List(model.logEntries.reversed()) { entry in
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.timestamp, format: .dateTime.hour().minute().second())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(entry.message)
                    .font(.subheadline)
                    .foregroundStyle(entry.isError ? .red : .primary)
                    .textSelection(.enabled)
            }
        }
        .overlay {
            if model.logEntries.isEmpty {
                ContentUnavailableView("No Events Yet", systemImage: "list.bullet.rectangle")
            }
        }
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !model.logExportText.isEmpty {
                ShareLink(item: model.logExportText)
                    .accessibilityLabel("Export Session Log")
            }
        }
        .onAppear { model.markLogRead() }
        .onDisappear { model.markLogRead() }
    }
}
