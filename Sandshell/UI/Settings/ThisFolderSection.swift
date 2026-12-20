import SwiftUI

/// General ▸ This Folder: the folder's badge and path, and whether it's the
/// one opened at launch.
struct ThisFolderSection: View {
    @ObservedObject var controller: WorkspaceController
    /// Whether this folder is the one opened at launch when no windows are
    /// restored (the app-global `RootFolderStore.defaultPath`).
    @State private var opensAtLaunch: Bool

    init(controller: WorkspaceController) {
        self.controller = controller
        let current = RootFolderStore.standardize(controller.rootURL.path)
        _opensAtLaunch = State(initialValue: RootFolderStore.defaultPath == current)
    }

    private var editing: RootProfile { controller.rootProfile }
    private var currentPath: String { RootFolderStore.standardize(controller.rootURL.path) }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                BadgeMark(color: .hex(editing.colorHex), content: .symbol(editing.icon), side: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(editing.name).font(.role(.title))
                    Text(controller.rootURL.path).font(.role(.code))
                        .foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
            }
            if !controller.isChats {
            Picker(selection: Binding(get: { controller.opensIn }, set: { controller.setOpensIn($0) })) {
                Text("In a sandbox").tag(AgentRunner.sandbox)
                Text("On this Mac").tag(AgentRunner.mac)
            } label: {
                Text("New chats start")
                Text((controller.opensIn == .mac
                      ? "As you, with no sandbox: they can open and change anything you can. Needs Node.js. Claude chats only, for now. "
                      : "In this folder’s sbx sandbox, which sees only its mounts. ")
                     + "With a chat selected, a new one starts where it runs. Add Account, at the foot of the sidebar, adds another account or place.")
            }
            .accessibilityIdentifier("general-agents-run")
            }
            Toggle("Open this folder at launch", isOn: $opensAtLaunch)
                .onChange(of: opensAtLaunch) { _, on in setOpensAtLaunch(on) }
                .accessibilityIdentifier("general-open-at-launch")
        } header: {
            Text("This Folder")
        } footer: {
            Text("Used only when Sandshell has no windows to restore at launch. "
                 + "Other folders are in the Open palette (⌘O).")
                .font(.role(.meta)).foregroundStyle(.secondary)
        }
    }

    /// Make this folder the one opened at launch, or stop it being that one
    /// (leaving another folder's choice alone).
    private func setOpensAtLaunch(_ on: Bool) {
        if on {
            RootFolderStore.defaultPath = currentPath
        } else if RootFolderStore.defaultPath == currentPath {
            RootFolderStore.defaultPath = nil
        }
    }
}
