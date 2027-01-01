import SwiftUI

/// Shows the bundled CREDITS.md, so the app and the repo never drift apart.
struct CreditsView: View {
    private var text: String {
        [("CREDITS", "md"), ("MoltenVK-LICENSE", "txt")].compactMap { name, ext in
            Bundle.main.url(forResource: name, withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }.joined(separator: "\n\n")
    }

    var body: some View {
        ScrollView {
            Text(verbatim: text).font(.footnote).textSelection(.enabled).padding()
        }
        .navigationTitle("Credits")
    }
}
