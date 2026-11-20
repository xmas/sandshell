import SwiftUI

/// The Open palette's header: the search field, and the sort of the folders
/// opened before. Return opens the selected row (⌥: with the other runner,
/// ⌘: set a new folder up first), ↑/↓ move the selection, ⇥ completes a path.
struct OpenFoldersHeader: View {
    @Binding var sort: OpenFoldersView.Sort
    @Binding var query: String
    /// The field's selection: the caret at the end of what's typed (not all
    /// of it selected), so ⌥⌘N's "~/" is gone on, not typed over.
    @Binding var selection: TextSelection?
    var searchFocused: FocusState<Bool>.Binding
    let onSubmit: (OpenPalette.Intent) -> Void
    let onMove: (Int) -> KeyPress.Result
    let onComplete: () -> KeyPress.Result

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.role(.title)).foregroundStyle(.secondary)
            TextField("Open a folder: its name, or a path like ~/Code", text: $query, selection: $selection)
                .textFieldStyle(.plain)
                .font(.role(.title))
                .focused(searchFocused)
                .onKeyPress(keys: [.return]) { press in
                    onSubmit(press.modifiers.contains(.option) ? .otherRunner
                             : press.modifiers.contains(.command) ? .customize : .open)
                    return .handled
                }
                .onKeyPress(.upArrow) { onMove(-1) }
                .onKeyPress(.downArrow) { onMove(1) }
                .onKeyPress(.tab) { onComplete() }
                .accessibilityIdentifier("open-workspace-search")
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Clear Search")
            }
            Picker("Sort", selection: $sort) {
                ForEach(OpenFoldersView.Sort.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 130)
            .help("Sort the folders opened before")
            .accessibilityIdentifier("open-workspace-sort")
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }
}
