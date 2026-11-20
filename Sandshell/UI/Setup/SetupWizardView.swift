import SwiftUI

/// Setting a folder up, on one sheet: used for the first-launch Welcome
/// (`welcome: true`, adds the intro and a "Default" shortcut) and for a new
/// folder from the Open palette (⌘↩). Only the folder has no default: how it
/// runs, what its sandbox sees, its kits and its look are each a line with a
/// default and a Change… that opens it in place — so Open works as soon as
/// there's a folder. On this Mac there's no sandbox: just the folder and its
/// look. A folder opened before opens as it is.
struct SetupWizardView: View {
    let welcome: Bool
    let onCreate: (URL, RootProfile, MountPolicy, [String], AgentRunner) -> Void
    let onDefault: () -> Void
    let onCancel: () -> Void
    /// The chosen folder is a workspace the app already knows — open it like any
    /// other existing workspace instead of setting it up again.
    let onOpenExisting: (URL) -> Void

    /// The line that's open for changing (one at a time).
    enum Part: Equatable { case mounts, kits, look }

    @State private var rootPath: String
    /// The chosen folder has been opened before (registered, or carrying a
    /// configured `.sandshell/config.json`). Checked when a folder is chosen.
    @State private var isKnownWorkspace: Bool
    @State private var runner: AgentRunner
    @State private var icon: String
    @State private var colorHex: String
    @State private var sidebarHex: String
    /// Look changed by hand: a new folder no longer re-derives it from its name.
    @State private var lookEdited = false
    @State private var mountModel: MountConfigModel
    @State private var kitModel: KitConfigModel
    @State private var open: Part?

    private let home = URL.homeDirectory
    /// An open line's editor (Mounts, Kits, Look).
    static let editorHeight: CGFloat = 300

    init(welcome: Bool, defaultRoot: URL,
         onCreate: @escaping (URL, RootProfile, MountPolicy, [String], AgentRunner) -> Void,
         onDefault: @escaping () -> Void = {},
         onCancel: @escaping () -> Void = {},
         onOpenExisting: @escaping (URL) -> Void = { _ in },
         runner: AgentRunner = OpenPalette.defaultRunner()) {
        self.welcome = welcome
        self.onCreate = onCreate
        self.onDefault = onDefault
        self.onCancel = onCancel
        self.onOpenExisting = onOpenExisting
        let path = Self.plainPath(defaultRoot)
        let p = RootProfile.makeDefault(path: path)
        _rootPath = State(initialValue: path)
        _isKnownWorkspace = State(initialValue: RootFolderStore.isKnown(path))
        _runner = State(initialValue: runner)
        _icon = State(initialValue: p.icon)
        _colorHex = State(initialValue: p.colorHex)
        _sidebarHex = State(initialValue: p.sidebarHex)
        let home = URL.homeDirectory
        _mountModel = State(initialValue: MountConfigModel(home: home, root: defaultRoot, policy: .makeDefault(home: home)))
        _kitModel = State(initialValue: KitConfigModel(enabledRefs: KitStore.defaultRefs))   // registry defaults preselected
    }

    private var rootURL: URL { URL(filePath: rootPath, directoryHint: .checkFileSystem) }
    private var profile: RootProfile {
        RootProfile(path: Self.plainPath(rootURL), icon: icon, colorHex: colorHex, sidebarHex: sidebarHex)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                SetupFolderCard(profile: profile, isKnown: isKnownWorkspace, onChoose: chooseFolder, onDrop: setFolder)
                if !isKnownWorkspace {
                    SetupRunnerPicker(runner: $runner)
                    VStack(spacing: 0) {
                        if runner == .sandbox {
                            SetupSummaryRow(title: "Mounts", summary: Self.mountSummary(mountModel.policy(), home: home),
                                            isOpen: open == .mounts) { toggle(.mounts) }
                            if open == .mounts {
                                MountConfigView(model: mountModel, confirmTitle: "", confirmInfo: "",
                                                onConfirm: { _ in }, onCancel: {}, embedded: true)
                                    .frame(height: Self.editorHeight)
                            }
                            Divider()
                            SetupSummaryRow(title: "Kits", summary: Self.kitSummary(kitModel.enabledRefs, registry: kitModel.registry),
                                            isOpen: open == .kits) { toggle(.kits) }
                            if open == .kits {
                                KitConfigView(model: kitModel, embedded: true)
                                    .frame(height: Self.editorHeight)
                            }
                            Divider()
                        }
                        SetupSummaryRow(title: "Look", summary: lookEdited ? "Chosen" : "From its name",
                                        mark: profile, isOpen: open == .look) { toggle(.look) }
                        if open == .look {
                            ScrollView {
                                FolderLookEditor(icon: $icon, colorHex: $colorHex, sidebarHex: $sidebarHex)
                                    .padding(.vertical, 8)
                            }
                            .frame(height: Self.editorHeight)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
                }
            }
            .padding(18)
            Divider()
            footer
        }
        // As tall as it needs: the window grows by an editor while one is open.
        .frame(width: 580)
        .onChange(of: runner) { _, _ in if open != .look { open = nil } }
        .onChange(of: icon) { _, _ in lookEdited = true }
        .onChange(of: colorHex) { _, _ in lookEdited = true }
        .onChange(of: sidebarHex) { _, _ in lookEdited = true }
    }

    private var header: some View {
        VStack(spacing: 6) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon).resizable().frame(width: 48, height: 48).accessibilityHidden(true)
            }
            Text(welcome ? "Welcome to Sandshell" : "Open a Folder").font(.role(.title))
            if welcome {
                Text("Choose where you want to do your work. Everything else has a default you can change later.")
                    .font(.role(.body)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
            }
        }
        .padding(.top, 18).padding(.bottom, 12)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if welcome {
                Button("Default", action: onDefault).help("Create ~/Sandshell with default settings.")
            } else {
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            }
            Spacer()
            Button(isKnownWorkspace ? "Open Workspace" : "Open") {
                if isKnownWorkspace || RootFolderStore.isKnown(rootPath) { return onOpenExisting(rootURL) }
                onCreate(rootURL, profile, mountModel.policy(), kitModel.enabledRefs, runner)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("setup-open")
        }
        .padding(16)
    }

    private func toggle(_ part: Part) {
        withAnimation(.easeOut(duration: 0.15)) { open = open == part ? nil : part }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder you want to work in."
        panel.directoryURL = rootURL.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url { setFolder(url) }
    }

    /// A folder chosen or dropped: what its sandbox sees follows it; its look,
    /// unless changed by hand, comes from its name.
    private func setFolder(_ url: URL) {
        rootPath = Self.plainPath(url)
        isKnownWorkspace = RootFolderStore.isKnown(rootPath)
        mountModel = MountConfigModel(home: home, root: rootURL, policy: mountModel.policy())
        if !lookEdited {
            let p = RootProfile.makeDefault(path: rootPath)
            icon = p.icon; colorHex = p.colorHex; sidebarHex = p.sidebarHex
            lookEdited = false
        }
    }

    // MARK: Summaries

    /// What a sandbox with `policy` sees, in a line: the folder, then what's
    /// added (read-only ones say so), then the agents' settings.
    static func mountSummary(_ policy: MountPolicy, home: URL) -> String {
        let extra = policy.selections.map { spec in
            spec.path.path(percentEncoded: false).tildeAbbreviated.trimmingSuffix("/") + (spec.readonly ? " (read-only)" : "")
        }
        let shown = extra.prefix(2) + (extra.count > 2 ? ["+\(extra.count - 2) more"] : [])
        return (["This folder"] + shown + ["your agents’ settings"]).joined(separator: " · ")
    }

    /// The kits a sandbox gets, by name, in a line.
    static func kitSummary(_ refs: [String], registry: [KitRef]) -> String {
        guard !refs.isEmpty else { return "None" }
        let names = refs.map { ref in
            registry.first { $0.ref == ref }?.displayName ?? KitStore.displayName(ref)
        }
        return names.prefix(3).joined(separator: " · ") + (names.count > 3 ? " · +\(names.count - 3) more" : "")
    }

    /// A file URL's path without the trailing "/" a directory URL carries
    /// (`path(percentEncoded:)` keeps it; the old `path` dropped it).
    nonisolated static func plainPath(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
