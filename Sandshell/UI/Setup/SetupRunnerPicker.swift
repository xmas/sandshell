import SwiftUI

/// The setup sheet's "Runs": on this Mac or in a sandbox, two cards that say
/// what each means.
struct SetupRunnerPicker: View {
    @Binding var runner: AgentRunner

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Runs").font(.role(.meta)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                card(.mac, title: "On this Mac", symbol: "laptopcomputer", tint: .orange,
                     detail: "Starts right away, as you. Sees what you can; asks before edits.")
                card(.sandbox, title: "In a sandbox", symbol: "cube", tint: .teal,
                     detail: "Its own VM, seeing only what’s below. Needs Docker sbx.")
            }
        }
    }

    private func card(_ value: AgentRunner, title: String, symbol: String, tint: Color, detail: String) -> some View {
        let selected = runner == value
        return Button { runner = value } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(title).font(.role(.bodyEmphasis))
                    Spacer()
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(tint) }
                }
                Text(detail).font(.role(.meta)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? tint.opacity(0.1) : Color.clear)
                    .strokeBorder(selected ? tint.opacity(0.8) : Color(nsColor: .separatorColor))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(value == .mac ? "setup-runs-mac" : "setup-runs-sandbox")
    }
}
