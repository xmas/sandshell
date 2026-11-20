import SwiftUI

/// The Open palette's rows (already matched and sorted), or why there are
/// none. A click opens a row; the keyboard selection is kept in view.
struct OpenFoldersList: View {
    let rows: [OpenPalette.Row]
    /// How each known folder runs (by path).
    let runners: [String: AgentRunner]
    /// How a new folder would.
    let newRunner: AgentRunner
    /// Whether any folder is known at all (no workspaces yet vs. no matches).
    let hasAnyRoots: Bool
    let query: String
    /// The row Return opens.
    let selectedID: OpenPalette.Row.ID?
    let onOpen: (OpenPalette.Row) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows == [.choose] { empty }
                    ForEach(rows) { row in
                        OpenFoldersRow(row: row, runner: runner(of: row), isSelected: row.id == selectedID) { onOpen(row) }
                            .id(row.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: selectedID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id, anchor: nil) } }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func runner(of row: OpenPalette.Row) -> AgentRunner {
        if case .known(let p) = row { return runners[p.path] ?? .sandbox }
        return newRunner
    }

    /// Nothing matched: why, above Choose….
    @ViewBuilder private var empty: some View {
        Group {
            if OpenPalette.isPath(query) {
                Text("No folder there").font(.role(.body)).foregroundStyle(.secondary)
            } else if hasAnyRoots {
                Text("No folder you’ve opened is called “\(query)”. Type a path, like ~/Code, to find any folder.")
                    .font(.role(.body)).foregroundStyle(.secondary)
            } else {
                Text("No folders yet. Type a path, like ~/Code, or choose one.")
                    .font(.role(.body)).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24).padding(.vertical, 18)
    }
}
