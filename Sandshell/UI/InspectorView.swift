import SwiftUI

/// Sandshell Settings (`SettingsWindowController`, ⌘,): the app's own
/// settings, the same whichever folder is in front. A fixed-size view with a
/// tab strip at the top and the selected pane below; Esc closes the window.
/// A folder's settings are its Folder Settings (⇧⌘,).
struct InspectorView: View {
    /// The pane shown, which the Settings window can change too.
    let selection: InspectorSelection
    /// A folder whose window can list this Mac's sandboxes (any will do: the
    /// list is the machine's). Nil with no folder open.
    let sandboxes: WorkspaceController?
    let onClose: () -> Void
    var onPaneChange: (InspectorPane) -> Void = { _ in }

    private var pane: InspectorPane { selection.pane }

    /// Post (object: the workspace's controller) to open its Folder Settings
    /// on a pane (userInfo "pane": a `FolderSettingsPane` raw value).
    static let openRequest = Notification.Name("SandshellOpenSettingsPane")

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            Divider()
            paneContent
                .frame(width: pane == .network ? nil : InspectorMetrics.paneWidth, height: InspectorMetrics.paneHeight, alignment: .top)
                .clipped()
        }
        // (Network's grid is as wide as its sandboxes need.)
        .frame(width: pane == .network ? nil : InspectorMetrics.paneWidth + 20)
        .background(.windowBackground)
        // Esc closes (no Done button: it's a window, with a close button).
        .background {
            Button("Close", action: onClose).keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .onChange(of: pane) { _, p in onPaneChange(p) }
    }

    /// Settings-style row of tinted icon tabs.
    private var tabStrip: some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            ForEach(InspectorPane.allCases) { p in
                InspectorTabButton(pane: p, isSelected: pane == p) { selection.select(p) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    @ViewBuilder private var paneContent: some View {
        switch pane {
        case .general:
            AppGeneralPane()
        case .accounts:
            AppAccountsPane()
        case .appearance:
            AppAppearancePane()
        case .editor:
            EditorPaneView(settings: .shared)
        case .sandboxes:
            if let sandboxes {
                SandboxesPaneView(controller: sandboxes)
            } else {
                ContentUnavailableView("No Folder Open", systemImage: "shippingbox",
                                       description: Text("Open a folder to list this Mac’s sandboxes."))
            }
        case .network:
            NetworkRulesPane()
        case .remote:
            Form { RemoteControlSettingsSection(hub: .shared, devices: .shared) }
                .formStyle(.grouped)
        }
    }
}

/// Settings ▸ General: what Sandshell does while you're away, and the note over the chat bar, in every folder.
private struct AppGeneralPane: View {
    @AppStorage(ChatSession.keepsRunningKey) private var keepChatsRunning = true
    @AppStorage(StatusMenuController.key) private var menuBarStatus = true
    @State private var keepAwake = KeepAwake.isEnabled
    @State private var showsWorkingOn = WorkingOn.isOn

    var body: some View {
        Form {
            Section {
                Toggle("Keep chats running when Sandshell quits", isOn: $keepChatsRunning)
                Toggle("Keep the Mac awake while agents work", isOn: $keepAwake)
                    .onChange(of: keepAwake) { _, on in KeepAwake.isEnabled = on }
                Toggle("Show agents’ status in the menu bar", isOn: $menuBarStatus)
                    .onChange(of: menuBarStatus) { _, on in StatusMenuController.isEnabled = on }
            } header: {
                Text("While You’re Away")
            } footer: {
                Text("A Claude or Codex chat’s turn finishes in its sandbox after Sandshell quits or its window closes, "
                     + "and the chat picks up where it is when you’re back.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
            Section("Chats") { WorkingOnToggle(isOn: $showsWorkingOn) }
            Section {
                Text("A folder’s own settings — where its chats start, its sandbox, kits and look — are in its "
                     + "Folder Settings: File ▸ Folder Settings… (⇧⌘,).")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings ▸ Accounts: the Claude accounts on this Mac — its own `~/.claude`,
/// and the ones folders can use instead (`ClaudeAccounts`).
private struct AppAccountsPane: View {
    private let home = URL.homeDirectory

    var body: some View {
        Form {
            Section {
                row(name: "This Mac", account: nil)
                ForEach(ClaudeAccounts.names(home: home), id: \.self) { row(name: $0, account: $0) }
            } header: {
                Text("Claude")
            } footer: {
                Text("A folder picks which of these it uses, on this Mac or for its sandboxes, in Folder Settings ▸ "
                     + "Accounts. Sign in again from the account’s menu, under its name in the sidebar.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func row(name: String, account: String?) -> some View {
        let folder = account == nil ? home.appending(path: ".claude") : ClaudeAccounts.claudeHome(account, home: home)
        return LabeledContent {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                .controlSize(.small)
        } label: {
            Text(name)
            Text(ClaudeAccounts.email(account, home: home) ?? "Not signed in")
        }
        .accessibilityIdentifier("settings-account-\(account ?? "mac")")
    }
}

/// Settings ▸ Appearance: light, dark, or as the Mac is. A folder's colors
/// and terminal theme are its own (Folder Settings).
private struct AppAppearancePane: View {
    @ObservedObject private var appearance = AppAppearance.shared
    @State private var roundsCorners = ScreenCorners.isOn
    @State private var density = SidebarDensity.current
    @State private var sortsByActivity = SidebarSorting.byActivity
    @State private var showsRail = SidebarRail.isOn

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance.mode) {
                    ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("A folder’s icon, colors and terminal theme: its Folder Settings ▸ General and Terminal.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
            Section("Sidebar") {
                Picker("Rows", selection: $density) {
                    ForEach(SidebarDensity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .onChange(of: density) { _, new in SidebarDensity.current = new }
                .accessibilityIdentifier("settings-sidebar-rows")
                Toggle("Keep the sidebar dark in light mode", isOn: $appearance.sidebarStaysDark)
                    .accessibilityIdentifier("settings-sidebar-dark")
                Toggle("Sort sessions by activity", isOn: $sortsByActivity)
                    .onChange(of: sortsByActivity) { _, on in SidebarSorting.byActivity = on }
                    .accessibilityIdentifier("settings-sidebar-sorts")
                Toggle("Show a slim rail when the sidebar is hidden", isOn: $showsRail)
                    .onChange(of: showsRail) { _, on in SidebarRail.isOn = on }
                    .accessibilityIdentifier("settings-sidebar-rail")
            }
            Section("Full Screen") {
                Toggle("Round the window’s corners", isOn: $roundsCorners)
                    .onChange(of: roundsCorners) { _, on in ScreenCorners.isOn = on }
                    .accessibilityIdentifier("settings-round-corners")
            }
        }
        .formStyle(.grouped)
    }
}
