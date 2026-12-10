import SwiftUI

struct TranscriptChangesView: View {
    let changes: [HistoryDiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                Label("Removed", systemImage: "minus")
                Label("Added", systemImage: "plus")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(changes.indices, id: \.self) { index in
                let line = changes[index]
                let color: Color = line.kind == .removed ? .red : line.kind == .added ? .green : .clear
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: line.kind == .removed ? "−" : line.kind == .added ? "+" : " ")
                        .font(.system(.body, design: .monospaced))
                        .accessibilityHidden(true)
                    Text(verbatim: line.text.isEmpty ? " " : line.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(6)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel(line))
            }
        }
        .textSelection(.enabled)
    }

    private func accessibilityLabel(_ line: HistoryDiffLine) -> Text {
        let text = Text(verbatim: line.text.isEmpty ? "¶" : line.text)
        switch line.kind {
        case .removed: return Text("Removed") + Text(verbatim: ": ") + text
        case .added: return Text("Added") + Text(verbatim: ": ") + text
        case .same: return text
        }
    }
}
