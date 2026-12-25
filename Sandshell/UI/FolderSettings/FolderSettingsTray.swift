import AppKit
import SwiftUI

// MARK: - Panes

/// Folder Settings' panes: what belongs to this folder (File ▸ Folder
/// Settings…, ⇧⌘,). The app's own settings are in the Settings window (⌘,).
enum FolderSettingsPane: String, CaseIterable, Identifiable {
    case general, accounts, sandbox, kits, terminal
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .accounts: "person"
        case .sandbox: "cube"
        case .kits: "briefcase"
        case .terminal: "terminal"
        }
    }

    private static let lastKey = "folderSettingsPane"
    /// The pane used last, which the tray opens on.
    static func last(in defaults: UserDefaults) -> FolderSettingsPane {
        defaults.string(forKey: lastKey).flatMap(Self.init(rawValue:)) ?? .general
    }
    func remember(in defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.lastKey) }
}

// MARK: - Colors

extension DeskColors {
    /// Folder Settings' tray: carved into the desk, a deep (dark) or soft
    /// (light) shade of the sidebar's hue.
    var tray: NSColor {
        let (h, s, _) = side.hslComponents
        return .hsl(h, min(s, 0.42) * 0.6, isDark ? 0.09 : 0.83)
    }
    /// Its edge, inside the cut.
    var trayEdge: NSColor { isDark ? .black.withAlphaComponent(0.6) : .black.withAlphaComponent(0.09) }
    /// The lit lip along the cut's lower edge.
    var trayLip: NSColor { isDark ? .white.withAlphaComponent(0.07) : .white.withAlphaComponent(0.85) }
    /// The shadow the desk casts into it.
    var trayShadowOpacity: Float { isDark ? 0.85 : 0.24 }
}

// MARK: - The tray

/// The folder's settings, beside the desk: the window's last split item, a
/// tray carved into the desk. Opening it narrows the desk; closing it gives
/// the room back (in a window or full screen alike).
@MainActor
final class FolderSettingsTrayController: NSViewController {
    static let width: CGFloat = 460
    /// Room for its tabs, each as wide as the widest.
    static let minimumWidth: CGFloat = 450

    let model: FolderSettingsTrayModel
    private weak var workspace: WorkspaceController?
    private let well = TrayWellView()
    /// The panes, only while the tray is open (they follow the controller,
    /// whose clock ticks every second).
    private var hosting: NSView?
    /// Close was asked for (✕, Esc).
    var onClose: (() -> Void)?

    init(workspace: WorkspaceController, defaults: UserDefaults = .standard) {
        self.workspace = workspace
        model = FolderSettingsTrayModel(defaults: defaults)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let desk = NSView()   // clear: the window's desk is behind it
        well.translatesAutoresizingMaskIntoConstraints = false
        desk.addSubview(well)
        NSLayoutConstraint.activate([
            well.topAnchor.constraint(equalTo: desk.topAnchor, constant: DeskView.gap),
            well.leadingAnchor.constraint(equalTo: desk.leadingAnchor),
            well.trailingAnchor.constraint(equalTo: desk.trailingAnchor, constant: -DeskView.gap),
            well.bottomAnchor.constraint(equalTo: desk.bottomAnchor, constant: -DeskView.gap),
        ])
        desk.setAccessibilityElement(true)
        desk.setAccessibilityRole(.group)
        desk.setAccessibilityLabel("Folder Settings")
        desk.setAccessibilityIdentifier("folder-settings")
        view = desk
    }

    func setDesk(_ colors: DeskColors) {
        _ = view
        well.apply(colors)
    }

    /// Put the panes in, on `pane` (else the one used last).
    func attach(on pane: FolderSettingsPane?) {
        _ = view
        if let pane { model.pane = pane }
        guard hosting == nil, let workspace else { return }
        let root = FolderSettingsView(controller: workspace, model: model,
                                      onClose: { [weak self] in self?.onClose?() })
        let hosting = NSHostingView(rootView: root)
        // The width is the person's: a pane's ideal one would move the edge
        // each time another is picked.
        hosting.sizingOptions = []
        // No room for the window's title bar: the tray starts under most of it.
        hosting.safeAreaRegions = []
        self.hosting = hosting
        well.setContent(hosting)
    }

    /// Take the panes out (the tray is closed), dropping unapplied edits.
    func detach() {
        hosting?.removeFromSuperview()
        hosting = nil
    }

    /// Keyboard focus into the tray, so Esc and Tab work there.
    func focus() {
        guard let hosting else { return }
        view.window?.makeFirstResponder(hosting)
    }

    /// Whether keyboard focus is somewhere in the tray.
    var hasFocus: Bool {
        guard let hosting, let responder = view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: hosting)
    }
}

@MainActor
final class FolderSettingsTrayModel: ObservableObject {
    @Published var pane: FolderSettingsPane {
        didSet { pane.remember(in: defaults) }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pane = .last(in: defaults)
    }
}

/// The tray's cut in the desk: rounded, set down into it — the desk's shadow
/// falls in from the top and leading edges, and a lit lip runs under it.
final class TrayWellView: NSView {
    static let radius: CGFloat = 18

    private let lip = CALayer()
    private let fill = CALayer()
    private let inner = CAShapeLayer()
    private let clip = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        for l in [lip, fill] {
            l.cornerRadius = Self.radius
            l.cornerCurve = .continuous
            layer?.addSublayer(l)
        }
        fill.masksToBounds = true
        fill.borderWidth = 1
        inner.fillRule = .evenOdd
        inner.fillColor = NSColor.black.cgColor
        inner.shadowColor = NSColor.black.cgColor
        inner.shadowRadius = 9
        inner.shadowOffset = CGSize(width: 3, height: -4)   // down and in, from the top-leading edges
        fill.addSublayer(inner)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = Self.radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clip)
        NSLayoutConstraint.activate([
            clip.topAnchor.constraint(equalTo: topAnchor),
            clip.leadingAnchor.constraint(equalTo: leadingAnchor),
            clip.trailingAnchor.constraint(equalTo: trailingAnchor),
            clip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func apply(_ colors: DeskColors) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.backgroundColor = colors.tray.cgColor
        fill.borderColor = colors.trayEdge.cgColor
        lip.backgroundColor = colors.trayLip.cgColor
        inner.shadowOpacity = colors.trayShadowOpacity
        CATransaction.commit()
    }

    func setContent(_ content: NSView) {
        clip.subviews.forEach { $0.removeFromSuperview() }
        content.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: clip.topAnchor),
            content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
        ])
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        lip.frame = bounds.offsetBy(dx: 0, dy: isFlipped ? 1 : -1)
        inner.frame = bounds
        let path = CGMutablePath()
        path.addRect(bounds.insetBy(dx: -40, dy: -40))
        path.addRoundedRect(in: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius)
        inner.path = path
        CATransaction.commit()
    }
}

// MARK: - The panes

/// Folder Settings: the folder's name, its panes, and the one picked. Esc
/// (with focus in it) or ✕ closes it.
struct FolderSettingsView: View {
    @ObservedObject var controller: WorkspaceController
    @ObservedObject var model: FolderSettingsTrayModel
    let onClose: () -> Void

    private var profile: RootProfile { controller.rootProfile }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                BadgeMark(color: .hex(profile.colorHex), content: .symbol(profile.icon), side: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.name).font(.role(.title)).lineLimit(1)
                    Text("Folder Settings").font(.role(.meta)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Close Folder Settings", systemImage: "xmark", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close Folder Settings (Esc)")
                    .accessibilityIdentifier("folder-settings-close")
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 10)

            ViewTabs(title: "Pane", tabs: FolderSettingsPane.allCases.map { .init(value: $0, title: $0.title, symbol: $0.symbol) },
                     selection: $model.pane)
            .padding(.horizontal, 14)
            .padding(.bottom, 4)
            .accessibilityIdentifier("folder-settings-panes")

            paneContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(\.settingsPaneHasFixedSize, false)
        .scrollContentBackground(.hidden)
        .onExitCommand(perform: onClose)
    }

    @ViewBuilder private var paneContent: some View {
        switch model.pane {
        case .general: FolderGeneralPane(controller: controller)
        case .accounts: FolderAccountsPane(controller: controller)
        case .sandbox: FolderSandboxPane(controller: controller)
        case .kits: FolderKitsPane(controller: controller)
        case .terminal: TerminalPaneView(theme: controller.theme)
        }
    }
}

/// General: where new chats start, the primary agent, the archive, the
/// folder's look, and the folders in it sessions start in, once it has any.
private struct FolderGeneralPane: View {
    @ObservedObject var controller: WorkspaceController
    @State private var archiveMinutes: Double

    init(controller: WorkspaceController) {
        self.controller = controller
        _archiveMinutes = State(initialValue: Self.minutes(controller.archiveInterval))
    }

    private static func minutes(_ interval: TimeInterval) -> Double { (interval / 60).rounded() }

    var body: some View {
        Form {
            ThisFolderSection(controller: controller)
            Section("Chats") {
                Picker("Primary Agent", selection: Binding(get: { controller.primaryAgent },
                                                           set: { controller.setPrimaryAgent($0) })) {
                    ForEach(controller.availableAgents) { Text($0.displayName).tag($0) }
                }
                Stepper(value: $archiveMinutes, in: 1...240, step: 1) {
                    Text("Auto-archive every \(Int(archiveMinutes)) min")
                }
                .onChange(of: archiveMinutes) { _, new in controller.setArchiveInterval(new * 60) }
                .onChange(of: controller.archiveInterval) { _, new in archiveMinutes = Self.minutes(new) }
            }
            Section {
                FolderAppearanceRows(theme: controller.theme)
                AppearanceEditor(folderName: controller.rootProfile.name,
                                 icon: bind(\.icon), colorHex: bind(\.colorHex),
                                 sidebarHex: bind(\.sidebarHex), theme: controller.theme)
            } header: {
                Text("Look")
            } footer: {
                Text("Only on this Mac.").font(.role(.meta)).foregroundStyle(.secondary)
            }
            // The first is added from the sidebar's + ▸ In Folder.
            if controller.folders.contains(where: { !$0.isRoot }) {
                StartFoldersSection(controller: controller)
            }
        }
        .formStyle(.grouped)
    }

    private func bind(_ keyPath: WritableKeyPath<RootProfile, String>) -> Binding<String> {
        Binding(get: { controller.rootProfile[keyPath: keyPath] },
                set: { value in controller.updateRootProfile { $0[keyPath: keyPath] = value } })
    }
}

/// This folder's light or dark, and its sidebar's rows and color.
struct FolderAppearanceRows: View {
    @ObservedObject var theme: ThemeController

    var body: some View {
        Picker("Appearance", selection: $theme.appearance) {
            ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("folder-settings-appearance")
        Picker("Sidebar Rows", selection: $theme.sidebarRows) {
            ForEach(SidebarDensity.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("folder-settings-sidebar-rows")
        Toggle("Keep the sidebar dark in light mode", isOn: $theme.sidebarStaysDark)
            .accessibilityIdentifier("folder-settings-sidebar-dark")
    }
}

/// Accounts: the folder's sections, and which Claude account its sandboxes use.
private struct FolderAccountsPane: View {
    @ObservedObject var controller: WorkspaceController

    var body: some View {
        Form {
            Section {
                ForEach(controller.places, id: \.self) { place in
                    LabeledContent(controller.accountTitle(place).text) {
                        Text(place.runner.placeTitle).foregroundStyle(.secondary)
                    }
                }
                Button("Add Account…") {
                    _ = NSApp.sendAction(#selector(AppDelegate.addSection(_:)), to: nil, from: nil)
                }
                .accessibilityIdentifier("folder-settings-add-account")
            } header: {
                Text("In This Folder")
            } footer: {
                Text("Each is a section of the sidebar. Its menu, under its name there, signs in again or removes it.")
                    .font(.role(.meta)).foregroundStyle(.secondary)
            }
            if !controller.isChats {
                Section("Sandboxes") {
                    ClaudeAccountRow(controller: controller)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Sandbox: what its agents can see, what it's built from, and how — one
/// Apply & Rebuild for the mounts.
private struct FolderSandboxPane: View {
    @ObservedObject var controller: WorkspaceController
    @State private var confirming = false

    var body: some View {
        PaneModelHost {
            MountConfigModel(home: controller.home, root: controller.rootURL, policy: controller.policy)
        } content: { model in
            VStack(spacing: 0) {
                Form {
                    Section("What Agents Can See") {
                        MountList(model: model, requireChanges: true)
                    }
                    SandboxImageSection(controller: controller)
                    Section {
                        Toggle(isOn: Binding(get: { controller.workspace.cloneRepo }, set: { controller.setCloneRepo($0) })) {
                            Text("Agents work on a private clone of the repo")
                            Text("The folder stays read-only to agents; their commits come back through the "
                                 + "sandbox-<name> git remote. Takes effect when the sandbox is next rebuilt.")
                        }
                        .disabled(controller.isGitRepository == false && controller.workspace.cloneRepo == false)
                        .accessibilityIdentifier("folder-settings-clone-repo")
                        Toggle(isOn: Binding(get: { controller.usesXcode == true }, set: { controller.setUsesXcode($0) })) {
                            Text("Agents can use this Mac’s Xcode")
                            Text("Build, test and run in Xcode, on this Mac. Takes effect when a sandbox is next made or rebuilt.")
                        }
                        .accessibilityIdentifier("folder-settings-xcode")
                    } header: {
                        Text("Agents")
                    } footer: {
                        if controller.isGitRepository == false {
                            Text("A private clone needs a git repository.").font(.role(.meta)).foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
                Divider()
                MountConfigFooter(
                    model: model, confirmTitle: "Apply & Rebuild",
                    confirmInfo: "Saves these mount changes and rebuilds the folder’s sandbox: it’s stopped and "
                        + "recreated with the new mounts, which ends any sessions running in it. Files are kept.",
                    cancelTitle: "Revert", requireChanges: true,
                    onConfirm: { _ in confirming = true }, onCancel: { model.revert() })
            }
            .confirmationDialog("Apply mount changes and rebuild?", isPresented: $confirming) {
                Button("Apply & Rebuild") {
                    controller.applyConfiguration(policy: model.policy())
                    model.commitBaseline()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The sandbox is stopped and recreated with the new mounts, ending any running sessions. "
                     + "Files are kept.")
            }
        }
    }
}

/// Tabs that switch what's shown below them: a symbol over each name, on one
/// track, and a pill of accent-tinted glass that slides to the picked one,
/// swelling a little inside the track. Not the system's (`.pickerStyle(.tabs)`):
/// its glass swells past its track at each click, and barely shows on the tray.
struct ViewTabs<Value: Hashable>: View {
    struct Tab {
        let value: Value
        let title: String
        var symbol: String?
    }

    let title: String
    let tabs: [Tab]
    @Binding var selection: Value
    @Namespace private var places
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.value) { tab in
                Button { selection = tab.value } label: { label(tab, isPicked: tab.value == selection) }
                    .buttonStyle(.plain)
                    .matchedGeometryEffect(id: tab.value, in: places)
            }
        }
        .background { pill }   // (behind, not beside: it fills what it's given)
        .padding(3)
        .background(.primary.opacity(colorScheme == .dark ? 0.07 : 0.13), in: .capsule)
        .animation(reducesMotion ? nil : .spring(duration: 0.35, bounce: 0.15), value: selection)
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(tabs, id: \.value) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.tabs)
        }
    }

    private var pill: some View {
        let fill = Color(nsColor: .controlAccentColor.deepened(forWhiteAt: colorScheme == .dark ? 4.5 : 6))
        return Color.clear
            // (None in tests: their pictures of a view lose what's behind glass.)
            .glassEffect(AppDelegate.isHostingTests ? .identity : .regular.tint(fill), in: .capsule)
            // Under the glass too, so it's there whatever the tint lets through.
            .background(fill, in: .capsule)
            .keyframeAnimator(initialValue: 1.0, trigger: selection) { pill, swell in
                pill.scaleEffect(y: reducesMotion ? 1 : swell)
            } keyframes: { _ in
                CubicKeyframe(1.08, duration: 0.14)
                SpringKeyframe(1, duration: 0.26)
            }
            .matchedGeometryEffect(id: selection, in: places, isSource: false)
    }

    private func label(_ tab: Tab, isPicked: Bool) -> some View {
        VStack(spacing: 2) {
            if let symbol = tab.symbol {
                Image(systemName: symbol).font(.symbol(.title)).frame(height: 18)
            }
            Text(tab.title).font(.role(tab.symbol == nil ? .body : .meta)).lineLimit(1)
        }
        .foregroundStyle(isPicked ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: tab.symbol == nil ? 24 : 44)
        .contentShape(.capsule)
    }
}

extension NSColor {
    /// This color, darkened no more than white text on it needs for `contrast`.
    func deepened(forWhiteAt contrast: Double) -> NSColor {
        guard let base = usingColorSpace(.sRGB) else { return self }
        return stride(from: 0, through: 0.9, by: 0.03).lazy
            .compactMap { base.blended(withFraction: $0, of: .black) }
            .first { $0.contrast(with: .white) >= contrast } ?? base
    }
}

/// Kits: the folder's kits, and the custom agents it offers (kits that are
/// whole agents), one above the other's switch.
private struct FolderKitsPane: View {
    let controller: WorkspaceController
    @State private var showsAgents = false

    var body: some View {
        VStack(spacing: 0) {
            ViewTabs(title: "Show", tabs: [.init(value: false, title: "Kits"), .init(value: true, title: "Custom Agents")],
                     selection: $showsAgents)
            .fixedSize()
            .padding(.top, 8)
            .accessibilityIdentifier("folder-settings-kits-or-agents")
            if showsAgents {
                AgentsInspectorPane(controller: controller)
            } else {
                KitsInspectorPane(controller: controller)
            }
        }
    }
}
