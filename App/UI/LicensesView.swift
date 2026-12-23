// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Shows the bundled `Licenses.txt`: source provenance, third-party notices and the app's license.
struct LicensesView: View {
    @State private var paragraphs: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    let paragraph = paragraphs[index]
                    if paragraph.hasPrefix("#") {
                        Text(verbatim: paragraph.trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
                            .font(.headline)
                            .padding(.top, 8)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        Text(verbatim: paragraph)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle("Licenses")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if paragraphs.isEmpty { paragraphs = Self.loadParagraphs() }
        }
    }

    /// Rejoins the file's hard-wrapped lines so paragraphs reflow to the screen width.
    private static func loadParagraphs() -> [String] {
        guard let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ["The license file is missing from this build."]
        }
        return text.components(separatedBy: "\n\n").compactMap { block in
            let joined = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "```" }
                .joined(separator: " ")
            return joined.isEmpty ? nil : joined
        }
    }
}
