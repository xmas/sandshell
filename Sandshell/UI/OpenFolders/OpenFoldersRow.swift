import SwiftUI

/// One row in the Open palette: a folder opened before (its icon, name,
/// path, how it runs and when it was last opened), a folder never opened
/// ("New", and how it would run), or Choose a Folder…. It owns its hover
/// highlight.
struct OpenFoldersRow: View {
    let row: OpenPalette.Row
    let runner: AgentRunner
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.role(.body)).lineLimit(1)
                    Text(subtitle).font(.role(.meta))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if row != .choose { runnerTag }
                if case .known(let root) = row, let opened = root.lastOpened {
                    Text(Format.relative(opened))
                        .font(.role(.meta))
                        // Tertiary is too faint on the accent fill; secondary reads there.
                        .foregroundStyle(isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                } else if row.isNew {
                    Text("New").font(.role(.meta)).foregroundStyle(.secondary)
                }
            }
            // On the accent fill, primary/secondary/tertiary turn white (fading with each level).
            .environment(\.backgroundProminence, isSelected ? .increased : .standard)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor
                          : isHovered ? Color(nsColor: .quaternaryLabelColor).opacity(0.5)
                          : Color.clear)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier(row == .choose ? "open-workspace-choose" : "open-workspace-row")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var icon: some View {
        switch row {
        case .known(let root): RootIconMark(profile: root, side: 28)
        case .new: BadgeMark(color: .hex("8E8E93"), content: .symbol("folder.fill"), side: 28)
        case .choose: BadgeMark(color: .hex("8E8E93"), content: .symbol("folder.badge.plus"), side: 28)
        }
    }

    private var title: String {
        switch row {
        case .known(let root): root.name
        case .new(let path): (path as NSString).lastPathComponent
        case .choose: "Choose a Folder…"
        }
    }

    private var subtitle: String {
        switch row {
        case .known(let root): root.path.tildeAbbreviated
        case .new(let path): path.tildeAbbreviated
        case .choose: "Or drop one here"
        }
    }

    /// How it runs (or would): on this Mac, or in a sandbox.
    private var runnerTag: some View {
        Label(runner == .mac ? "Mac" : "Sandbox", systemImage: runner == .mac ? "laptopcomputer" : "cube")
            .labelStyle(.titleAndIcon)
            .font(.role(.meta))
            .foregroundStyle(runner == .mac && !isSelected ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .help(runner == .mac ? "Its agents run on this Mac, as you" : "Its agents run in its sbx sandbox")
    }
}
