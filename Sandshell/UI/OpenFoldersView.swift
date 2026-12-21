import SwiftUI

/// The Open palette (⌘O, ⌥⌘N, "See More…" in the recents menus): one box for
/// every way into a folder. A name finds the folders Sandshell has opened,
/// each with its colored icon and how it runs (sorted by last-opened or name);
/// a path (`~/…`, `/…`) finds any folder on disk, ⇥ completing it. ↩ opens —
/// a folder never opened on defaults, no wizard; ⌥↩ with the other runner;
/// ⌘↩ sets a new folder up first. ↑/↓ move the selection (the top match by
/// default), Esc closes; a folder dropped on it opens.
struct OpenFoldersView: View {
    let onOpen: (URL, OpenPalette.Intent) -> Void
    let onChoose: () -> Void
    let onClose: () -> Void
    /// What's typed when it opens (⌥⌘N: "~/", ready for a path).
    var initialQuery = ""

    enum Sort: String, CaseIterable, Identifiable {
        case recent = "Recent", name = "Name"
        var id: String { rawValue }
    }

    @State private var sort: Sort = .recent
    @State private var query = ""
    /// Loaded when the palette appears, and again when the sort changes.
    @State private var roots: [RootProfile] = []
    /// How each known folder runs its agents (by path), read with `roots`.
    @State private var runners: [String: AgentRunner] = [:]
    /// Keyboard selection — the row Return opens. Follows the top match as
    /// the query changes; ↑/↓ move it.
    @State private var selectedID: OpenPalette.Row.ID?
    @FocusState private var searchFocused: Bool
    @State private var selection: TextSelection?

    private let home = NSHomeDirectory()
    private var rows: [OpenPalette.Row] { OpenPalette.rows(query: query, roots: roots, home: home) }
    /// Where a folder opened for the first time runs.
    private let newRunner = OpenPalette.defaultRunner()

    /// The roots matching `query`: name matches first, then path matches — both
    /// case- and diacritic-insensitive. All of them for a blank query.
    nonisolated static func filter(_ roots: [RootProfile], query: String) -> [RootProfile] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return roots }
        let byName = roots.filter { $0.name.localizedStandardContains(q) }
        let byPath = roots.filter { !$0.name.localizedStandardContains(q) && $0.path.localizedStandardContains(q) }
        return byName + byPath
    }

    var body: some View {
        let rows = self.rows
        let selected = Self.selection(in: rows, id: selectedID)
        VStack(spacing: 0) {
            OpenFoldersHeader(sort: $sort, query: $query, selection: $selection, searchFocused: $searchFocused,
                              onSubmit: openSelected, onMove: moveSelection, onComplete: complete)
            Divider()
            OpenFoldersList(rows: rows, runners: runners, newRunner: newRunner, hasAnyRoots: !roots.isEmpty,
                            query: query, selectedID: selected?.id) { open($0, .open) }
            Divider()
            OpenFoldersFooter(selected: selected, runner: selected.map(runner(of:)) ?? newRunner,
                              typingPath: OpenPalette.isPath(query), folderCount: roots.count, onChoose: onChoose)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = urls.first(where: { OpenPalette.subfolders($0.path(percentEncoded: false)) != nil }) else { return false }
            onOpen(folder, .open)
            return true
        }
        .onChange(of: sort) { _, _ in reload() }
        .onChange(of: query) { _, _ in selectedID = self.rows.first?.id }
        // Focus selects the whole field: put the caret back after what's typed.
        .onChange(of: searchFocused) { _, focused in if focused { caretAtEnd() } }
        .onAppear {
            query = initialQuery
            reload()
            searchFocused = true
            caretAtEnd()
        }
        .onExitCommand { onClose() }
    }

    /// How `row` runs: its folder's runner, or a new folder's default.
    private func runner(of row: OpenPalette.Row) -> AgentRunner {
        if case .known(let p) = row { return runners[p.path] ?? .sandbox }
        return newRunner
    }

    /// The row Return opens: the keyboard selection, else the top match.
    private static func selection(in rows: [OpenPalette.Row], id: OpenPalette.Row.ID?) -> OpenPalette.Row? {
        rows.first { $0.id == id } ?? rows.first
    }

    /// Move the keyboard selection by `delta` rows, clamped to the list.
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let rows = self.rows
        guard !rows.isEmpty else { return .ignored }
        let current = rows.firstIndex { $0.id == selectedID } ?? 0
        let next = min(max(current + delta, 0), rows.count - 1)
        selectedID = rows[next].id
        return .handled
    }

    /// ⇥: go on into the selected folder ("~/Code/" → "~/Code/sandshell/").
    private func complete() -> KeyPress.Result {
        guard let row = Self.selection(in: rows, id: selectedID), let next = OpenPalette.completion(for: row) else { return .ignored }
        query = next
        caretAtEnd()
        return .handled
    }

    /// The caret after what's typed (after focus lands, which selects it all).
    private func caretAtEnd() {
        Task { @MainActor in selection = TextSelection(insertionPoint: query.endIndex) }
    }

    private func openSelected(_ intent: OpenPalette.Intent) {
        if let row = Self.selection(in: rows, id: selectedID) { open(row, intent) }
    }

    private func open(_ row: OpenPalette.Row, _ intent: OpenPalette.Intent) {
        guard let path = row.path else { return onChoose() }
        onOpen(URL(filePath: path, directoryHint: .isDirectory), intent)
    }

    private func reload() {
        roots = sort == .recent ? RootFolderStore.byRecency() : RootFolderStore.byName()
        runners = Dictionary(roots.map { ($0.path, WorkspaceConfig.peekRunner(root: $0.url)) }, uniquingKeysWith: { a, _ in a })
        let rows = self.rows
        if !rows.contains(where: { $0.id == selectedID }) { selectedID = rows.first?.id }
    }
}

/// The palette's foot: what the keys do with the selected row, how many
/// folders Sandshell knows, and Choose Folder… (any folder, from a panel),
/// always there.
struct OpenFoldersFooter: View {
    let selected: OpenPalette.Row?
    let runner: AgentRunner
    let typingPath: Bool
    let folderCount: Int
    var onChoose: () -> Void = {}

    var body: some View {
        HStack(spacing: 14) {
            if let selected, selected != .choose {
                hint("↩", selected.isNew ? "Open" : "Open")
                hint("⌥↩", runner == .mac ? "Open in a Sandbox" : "Open on This Mac")
                if selected.isNew { hint("⌘↩", "Set Up…") }
            } else {
                hint("↩", "Choose a Folder…")
            }
            Spacer()
            if typingPath {
                hint("⇥", "Complete")
            } else {
                Text("^[\(folderCount) folder](inflect: true)")
                    .font(.role(.meta)).foregroundStyle(.tertiary)
            }
            Button(action: onChoose) {
                Label("Choose Folder…", systemImage: "folder.badge.plus").font(.role(.meta))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Open any folder on this Mac")
            .accessibilityIdentifier("open-choose-folder")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func hint(_ keys: String, _ what: String) -> some View {
        HStack(spacing: 5) {
            Text(keys).font(.role(.meta)).foregroundStyle(.secondary)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .quaternaryLabelColor).opacity(0.6)))
            Text(what).font(.role(.meta)).foregroundStyle(.secondary)
        }
    }
}
