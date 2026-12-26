import AppKit
import Combine
import SwiftUI
import WebKit

/// The main Finder-style window: a source-list sidebar of the workspace's
/// projects/sessions plus a detail pane, driven by `WorkspaceController`.
@MainActor
final class MainWindowController: NSWindowController {
    private var workspace: WorkspaceController?
    private var sidebar: SidebarListController?
    private var themeObserver: AnyCancellable?
    private var sidebarItem: NSSplitViewItem?
    /// The slim rail, beside the panes while the sidebar is hidden.
    private(set) var rail: RailHostController?
    private var railObserver: AnyCancellable?
    /// Files pane (tree + editor) on the trailing edge; follows the active session.
    private var filesPane: FilesPaneController?
    private var filesItem: NSSplitViewItem?
    /// Folder Settings (⇧⌘,): a tray carved into the desk after Files.
    var folderSettings: FolderSettingsTrayController?
    var folderSettingsItem: NSSplitViewItem?
    private var selectionObserver: AnyCancellable?
    /// The sandbox section follows its sandbox (running, stopped, busy).
    private var sandboxObserver: AnyCancellable?
    /// Sandbox ▸ Folder Access…'s popover.
    private var accessPopover: NSPopover?
    /// An account's sign-in terminal (Add Account…, Sign In…), kept while open.
    /// Where you're signing in, by account or sandbox: one window each.
    private var signInTerminals: [String: HostTerminalWindowController] = [:]
    /// Whether this window's Files inspector is open (per folder and window).
    private var filesVisibleKey = "filesPaneVisible"
    private var detail: PaneTreeController?
    /// This workspace's Search window (⇧⌘F), created on first use.
    private var searchWindow: SearchWindowController?
    /// Follows the Files sidebar however it collapses (toggle, menu, a drag).
    private var filesCollapseObserver: NSKeyValueObservation?
    private var folderSettingsObserver: NSKeyValueObservation?
    /// Follows the sidebar however it collapses: the top-left strip makes room
    /// for the traffic lights while it's hidden.
    private var sidebarCollapseObserver: NSKeyValueObservation?
    /// The workspace root this window is bound to (window-per-folder).
    let root: URL
    /// This window's theme controller (for chrome that opens its own windows,
    /// e.g. the host/debug terminals).
    var theme: ThemeController? { workspace?.theme }
    /// Top-left seed for cascading brand-new workspace windows (those without a
    /// remembered frame), so they don't open exactly on top of one another.
    private static var lastCascadePoint: NSPoint?
    /// Open another folder in its own window (set by `AppDelegate`).
    var onOpenWorkspace: ((URL) -> Void)?
    /// Called when this window closes so `AppDelegate` can drop it from its
    /// per-folder registry (lets the folder reopen later).
    var onClose: (() -> Void)?
    /// Called when this window becomes key (the app's menus follow it).
    var onBecomeKey: (() -> Void)?
    /// The tab bar's + was clicked.
    var onNewTab: (() -> Void)?

    /// Distinguishes duplicate windows on the same root so their frame-autosave
    /// names don't collide (index 0 keeps the legacy per-root name).
    let instanceIndex: Int

    /// The index for a new window on a root whose open windows hold `used`:
    /// the lowest free one, so it never shares a live window's autosave names.
    nonisolated static func freeInstanceIndex(used: [Int]) -> Int {
        let taken = Set(used)
        return (0...taken.count).first { !taken.contains($0) } ?? taken.count
    }

    /// The index for a new window on a root whose open windows hold `used`:
    /// `requested` (the one it had when the app quit) while no open window
    /// holds it, else the lowest free one.
    nonisolated static func instanceIndex(requested: Int?, used: [Int]) -> Int {
        if let requested, requested >= 0, !used.contains(requested) { return requested }
        return freeInstanceIndex(used: used)
    }

    /// The window's title, in Mission Control and the Window menu (its own
    /// title bar shows none): the app and the folder. A folder's second
    /// window has its number.
    nonisolated static func windowTitle(_ root: URL, instanceIndex: Int) -> String {
        "Sandshell - " + tabTitle(root, instanceIndex: instanceIndex)
    }

    /// Its tab's: the folder.
    nonisolated static func tabTitle(_ root: URL, instanceIndex: Int) -> String {
        root.lastPathComponent + (instanceIndex == 0 ? "" : " \(instanceIndex + 1)")
    }

    /// What a window's frame, split, Files and layout are saved under: its
    /// folder's path, each further window's apart.
    nonisolated static func windowName(_ path: String, instanceIndex: Int) -> String {
        path + (instanceIndex == 0 ? "" : "#\(instanceIndex)")
    }

    /// `restoresLayout: false` opens one fresh pane instead of the window's
    /// saved layout (Duplicate Window).
    init(root: URL, instanceIndex: Int = 0, restoresLayout: Bool = true) {
        self.root = root
        self.instanceIndex = instanceIndex
        // Open this folder's workspace before building the views that bind to it.
        guard let controller = try? WorkspaceController.open(root: root) else {
            fatalError("Sandshell: could not open the workspace at \(root.path)")
        }
        let thisWindow = Self.windowName(root.path, instanceIndex: instanceIndex)
        let window = TrafficLightInsetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // No toolbar: the traffic lights sit over the account rail (or, with
        // the sidebar hidden, in the first card's title bar).
        window.trafficLightCenterFromTop = TrafficLightInsetWindow.lightsCenter
        // We restore windows ourselves (AppDelegate + OpenWindows); opt out of
        // macOS's automatic state restoration so it never re-presents a sheet
        // (e.g. the per-root inspector) that was open at quit.
        window.isRestorable = false
        // Merge the title bar into the content: the panes' strips are the title
        // bar (each names what it shows), so the native title stays hidden.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none   // (full screen draws one under the tabs)
        // Per-root frame autosave so each folder's window remembers its own size.
        // Duplicate windows on the same root use a suffixed name so they don't
        // fight over one stored frame (and instead cascade — see below).
        window.setFrameAutosaveName("MainWindow-" + thisWindow)
        // macOS's own window tabs: folders' windows, only with each other. When
        // one opens as a tab by itself is System Settings' "Prefer tabs".
        window.tabbingMode = .automatic
        window.tabbingIdentifier = Self.tabbingIdentifier
        super.init(window: window)
        window.delegate = self

        workspace = controller
        // Short: Mission Control sets full screen windows' titles side by side.
        window.title = Self.windowTitle(root, instanceIndex: instanceIndex)
        window.tab.title = Self.tabTitle(root, instanceIndex: instanceIndex)
        controller.undoManager = window.undoManager

        let split = DeskSplitController()
        self.split = split
        // Its dividers are the desk, never a line.
        let splitView = DeskSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        split.splitView = splitView
        self.splitView = splitView
        // Sidebar and inspector widths (and whether they're collapsed), per window.
        split.splitView.autosaveName = "MainSplit-" + thisWindow
        filesVisibleKey = "filesPaneVisible:" + thisWindow

        let sidebarVC = SidebarListController(controller: controller)
        self.sidebar = sidebarVC
        sidebarVC.onOpenWorkspace = { [weak self] r in self?.onOpenWorkspace?(r) }
        sidebarVC.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        sidebarVC.onToggleInspector = { [weak self] in self?.toggleFolderSettings() }
        sidebarVC.onStopTask = { [weak self] sid, task in await self?.detail?.surfaces.chats[sid]?.session.stopBackgroundTask(task) ?? false }
        sidebarVC.onDropFiles = { [weak self] id, urls in
            self?.workspace?.selection = .session(id)
            self?.detail?.dropFiles(urls, on: id)
        }
        // (A plain item, not a "sidebar" one: those come with a backing of their
        // own, and the desk is behind this one too.)
        let sidebarItem = NSSplitViewItem(viewController: sidebarVC)
        sidebarItem.holdingPriority = .init(260)
        sidebarItem.canCollapseFromWindowResize = true
        // Resizable within a range; collapses (auto-collapses when dragged below
        // the minimum, since it's a sidebar item with canCollapse).
        sidebarItem.minimumThickness = AccountRail.width + 220
        sidebarItem.maximumThickness = AccountRail.width + 400
        sidebarItem.canCollapse = true
        self.sidebarItem = sidebarItem
        split.addSplitViewItem(sidebarItem)

        let detail = PaneTreeController(controller: controller, instanceIndex: instanceIndex,
                                        restoresLayout: restoresLayout)
        self.detail = detail
        detail.deskHost = splitView
        splitView.onLayout = { [weak self] in self?.placeCards() }
        detail.newSessionMenu = { [weak self] in self?.sidebar?.newSessionMenu() }
        detail.onShowFiles = { [weak self] changesOnly in self?.showInFiles(changesOnly: changesOnly) }
        detail.onOpenFile = { [weak self] url, line in self?.showInFiles(url, line: line) }
        detail.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        detail.onToggleFiles = { [weak self] in self?.toggleFiles() }
        // Files is on the same desk, and the sidebar maps it.
        detail.onDeskChange = { [weak self] in
            guard let self else { return }
            self.dressDesk()
            self.filesPane?.header.deskPosition = self.filesPosition
            self.sidebar?.refreshApps()
        }
        // The chat you're in is the tab's tooltip; the window is named for its folder alone.
        detail.onChromeChange = { [weak self] chrome in
            guard let self else { return }
            self.chatTitle = chrome?.title
            self.showTabToolTip()
            self.sidebar?.refreshSections()
        }
        // Files dropped anywhere nothing else takes them: the current session's.
        window.registerForDraggedTypes([.fileURL])
        window.fileDrop = { [weak self] in
            guard let self, case .session(let id)? = self.workspace?.selection else { return nil }
            return .init(highlight: { [weak self] shown in self?.detail?.showFileDrop(shown, on: id) },
                         drop: { [weak self] urls in self?.detail?.dropFiles(urls, on: id) })
        }
        // With the sidebar hidden, the slim rail stands in for it.
        let rail = RailHostController(model: RailModel(controller: controller), content: detail)
        self.rail = rail
        rail.model.newSessionMenu = { [weak self] in self?.sidebar?.newSessionMenu() }
        rail.model.onShowSidebar = { [weak self] in self?.setSidebarCollapsed(false) }
        rail.model.onToggleApps = { [weak self] id in self?.detail?.toggleApps(of: id) }
        rail.model.onShowCanvas = { [weak self] canvas, id, alone in self?.detail?.showCanvas(canvas, of: id, alone: alone) }
        rail.model.onPickApp = { [weak self] canvas, id, alone in self?.detail?.pickApp(canvas, of: id, alone: alone) }
        let detailItem = NSSplitViewItem(viewController: rail)
        detailItem.minimumThickness = Self.deskMinimum
        rail.onWidthChange = { [weak self, weak detailItem] width in
            detailItem?.minimumThickness = Self.deskMinimum + width
            self?.detail?.railShown = width > 0
        }
        // To the window's top: the panes' strips are its title bar.
        detailItem.allowsFullHeightLayout = true
        detailItem.titlebarSeparatorStyle = .none
        split.addSplitViewItem(detailItem)

        // Its tabs are this window's, whichever session's folder it shows
        // (not shared with a split Files pane on the same folder).
        let files = FilesPaneController(tabsKey: "filesTabs:inspector:" + thisWindow, layoutKey: thisWindow)
        self.filesPane = files
        files.onAddToChat = { [weak self] urls in
            guard let self, case .session(let id)? = self.workspace?.selection else { return }
            self.detail?.dropFiles(urls, on: id)
        }
        files.onAskAgent = { [weak self] text in
            guard let self, case .session(let id)? = self.workspace?.selection else { return NSSound.beep() }
            self.detail?.askAgent(text, on: id)
        }
        files.header.layoutItems = { [weak self] in self?.filesLayoutItems() ?? [] }
        files.header.onClose = { [weak self] in self?.setFilesShown(false) }
        // Files is the desk's last card, never a pane. As wide as you like; at
        // least what its shown columns need.
        let filesItem = NSSplitViewItem(viewController: files)
        filesItem.holdingPriority = .init(260)
        filesItem.minimumThickness = files.minimumWidth
        filesItem.maximumThickness = NSSplitViewItem.unspecifiedDimension
        files.onMinimumWidthChange = { [weak self] width in self?.filesMinimumWidthChanged(width) }
        filesItem.canCollapse = true
        filesItem.allowsFullHeightLayout = true
        filesItem.titlebarSeparatorStyle = .none
        filesItem.isCollapsed = !UserDefaults.standard.bool(forKey: filesVisibleKey)
        self.filesItem = filesItem
        split.addSplitViewItem(filesItem)
        // Folder Settings: the desk's last piece, closed until asked for.
        let tray = FolderSettingsTrayController(workspace: controller)
        tray.onClose = { [weak self] in self?.setFolderSettingsShown(false) }
        self.folderSettings = tray
        let trayItem = NSSplitViewItem(viewController: tray)
        trayItem.holdingPriority = .init(270)
        trayItem.minimumThickness = FolderSettingsTrayController.minimumWidth
        trayItem.maximumThickness = 620
        trayItem.canCollapse = true
        trayItem.allowsFullHeightLayout = true
        trayItem.titlebarSeparatorStyle = .none
        trayItem.isCollapsed = true
        self.folderSettingsItem = trayItem
        split.addSplitViewItem(trayItem)
        // Follow the active session's folder (the workspace root otherwise).
        selectionObserver = controller.$selection.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncFilesRoot() }
        }
        sandboxObserver = controller.$containerPhases.map { _ in () }
            .merge(with: controller.$sandboxBusy.map { _ in () })
            .merge(with: controller.$sandboxAccounts.map { _ in () })
            .sink { [weak self] in
                Task { @MainActor [weak self] in self?.sidebar?.refreshSections() }
            }

        let content = DeskWindowContent(split)
        content.onTabsChange = { [weak self, weak window] tabs in
            // The row with the traffic lights and the tabs has the two buttons
            // the sidebar's top has without it.
            let hasRow = tabs == .besideTrafficLights
            window?.trafficLightCenterFromTop = hasRow ? TrafficLightInsetWindow.tabRowCenter : TrafficLightInsetWindow.lightsCenter
            window?.hasTabRow = hasRow
            self?.sidebar?.isUnderTabRow = hasRow
            self?.rail?.model.isUnderTabRow = hasRow
            self?.detail?.isUnderTabRow = hasRow
            self?.detail?.tabBarShown = tabs != .none
        }
        content.onFullScreenChange = { [weak self] in self?.dressDesk() }
        self.content = content
        followTabMark(controller)
        window.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        window.onToggleSettings = { [weak self] in self?.toggleFolderSettings() }
        content.fill(window)
        // No toolbar: the cards' bars are the title bar, the sandbox's state is
        // in its account's heading; and, in DEBUG, a construction-tape banner.
        Self.forgetOldToolbarConfigurations()
        filesCollapseObserver = filesItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.filesVisibilityChanged() }
        }
        folderSettingsObserver = trayItem.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                let shown = self?.isFolderSettingsShown ?? false
                self?.sidebar?.inspectorShown = shown
                (self?.window as? TrafficLightInsetWindow)?.settingsButton.show(shown ? "Hide Folder Settings" : "Show Folder Settings", keys: "⇧⌘,", isOn: shown)
            }
        }
        sidebarCollapseObserver = sidebarItem.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] _, change in
            let collapsed = change.newValue ?? false
            MainActor.assumeIsolated {
                self?.detail?.sidebarHidden = collapsed
                (self?.window as? TrafficLightInsetWindow)?.sidebarButton.show(collapsed ? "Show Sidebar" : "Hide Sidebar", keys: "⌃⌘S")
                self?.updateRail(sidebarHidden: collapsed)
            }
        }
        railObserver = NotificationCenter.default.publisher(for: SidebarRail.didChange).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRail(sidebarHidden: self?.isSidebarCollapsed ?? false) }
        }
        filesVisibilityChanged()
        // (A saved split may remember it open: it opens only when asked.)
        trayItem.isCollapsed = true
        installDebugTapeIfNeeded()
        screenCorners = ScreenCorners(window)
        window.setContentSize(NSSize(width: 1240, height: 780))
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MainSplit-" + thisWindow) == nil {
            splitView.setPosition(AccountRail.width + 262, ofDividerAt: 0)
        }
        // Restore this folder's remembered frame; for a folder opened for the
        // first time, center the first window and cascade subsequent ones so
        // multiple workspaces don't stack exactly on top of each other.
        if !window.setFrameUsingName(window.frameAutosaveName) {
            if let last = Self.lastCascadePoint {
                Self.lastCascadePoint = window.cascadeTopLeft(from: last)
            } else {
                window.center()
                Self.lastCascadePoint = window.cascadeTopLeft(from: .zero)
            }
        }

        // The folder's light or dark, and the chrome's colors: again whenever
        // the resolved palette changes. Its other windows take theirs from this one.
        controller.folderWindow = window
        applyWindowTheme(controller.theme.colors)
        themeObserver = controller.theme.$colors.dropFirst().sink { [weak self] c in
            self?.applyWindowTheme(c)
        }

        // Container phases, subagents and the work timers stay current in
        // every window, a folder still being set up included.
        controller.startMonitoring()
        // Its config.json or state.json couldn't be read: it runs on defaults
        // or a fresh session list, so say so first.
        if let warning = UnreadableWorkspaceFile.warning(for: controller.takeOpenProblems()) {
            Alerts.inform(warning.title, warning.message, style: .warning, in: window)
        }
        // First open: configure mounts first (scripted runs take the defaults:
        // nobody's there to answer). Either way an existing sandbox is
        // attached to, and a missing one waits for the first session.
        if controller.needsConfiguration, AutomatedRun.isActive {
            controller.applyConfiguration(policy: controller.policy)
        } else if controller.needsConfiguration {
            presentMountConfig(for: controller)
        } else {
            controller.openPrimaryContainer()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// What folders' windows are tabbed by.
    static let tabbingIdentifier: NSWindow.TabbingIdentifier = "SandshellFolder"
    /// The window's split: sidebar, desk, Files, Folder Settings.
    private(set) var split: DeskSplitController?
    private weak var content: DeskWindowContent?
    private weak var splitView: DeskSplitView?
    /// The narrowest the desk gets: a card, and the desk around it.
    private static let deskMinimum: CGFloat = 420 + 2 * DeskView.gap

    /// The window in the desk's colors, Files in the theme's.
    private func applyWindowTheme(_ colors: ThemeColors) {
        let appearance = workspace?.theme.windowAppearance
        if window?.appearance != appearance { window?.appearance = appearance }
        filesPane?.applyChrome(colors)
        dressDesk()
    }

    /// The desk's color under everything the panes don't cover: the title
    /// bar's band, the dividers, and around Files.
    private func dressDesk() {
        guard let desk = workspace?.desk else { return }
        let isFullScreen = content?.isFullScreen == true
        if window?.backgroundColor != desk.side { window?.backgroundColor = desk.side }
        splitView?.ground.colors = isFullScreen ? desk.inFullScreen : desk
        let row = DeskColors.tabRow(dark: desk.isDark, fullScreen: isFullScreen)
        content?.rowColor = row
        (window as? TrafficLightInsetWindow)?.tabRowColor = row
        showTabMark()
        filesPane?.setDesk(desk)
        folderSettings?.setDesk(desk)
        placeFiles()
    }

    /// The cards moved: their soft edges follow.
    private func placeCards() {
        detail?.placeCards()
        placeFiles()
    }

    private func placeFiles() {
        guard let splitView else { return }
        let card = isFilesShown ? filesPane?.card : nil
        splitView.ground.show(card.map { [.init(id: ObjectIdentifier($0), frame: splitView.convert($0.bounds, from: $0))] } ?? [], of: .files)
    }

    // MARK: - The tab's mark

    private var tabMark = FolderTabMark()
    private var shownTabMark: (mark: SidebarMark?, dark: Bool) = (nil, false)
    private var tabMarkObserver: AnyCancellable?
    private var tabMarkQueued = false
    private var chatTitle: String?

    /// The folder's agents on its tab, for when it's behind another.
    private func followTabMark(_ controller: WorkspaceController) {
        let front = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification))
        tabMarkObserver = controller.$runtimes.map { _ in () }
            .merge(with: controller.$browsers.map { _ in () })
            .merge(with: NetworkRequests.shared.$pending.map { _ in () })
            .merge(with: front.map { _ in () })
            .sink { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.tabMarkQueued else { return }
                    self.tabMarkQueued = true
                    Task { @MainActor [weak self] in
                        self?.tabMarkQueued = false
                        self?.showTabMark()
                    }
                }
            }
    }

    private func showTabMark() {
        guard let window, let controller = workspace else { return }
        let states = Dictionary(controller.orderedSessions.map { ($0.id, SessionRowStatus.state(of: controller.runtime($0.id))) },
                                uniquingKeysWith: { a, _ in a })
        let asksYou = controller.browsers.values.contains { $0.contains(where: \.isAsking) }
            || !NetworkRequests.shared.pending(in: controller.containerName(for: controller.sandboxAgent)).isEmpty
        let mark = tabMark.update(states, asksYou: asksYou, isBehind: window.isBehindAnotherTab)
        let dark = controller.desk.isDark
        guard mark != shownTabMark.mark || dark != shownTabMark.dark else { return }
        shownTabMark = (mark, dark)
        window.tab.accessoryView = mark.map { TabMarkView($0, dark: dark) }
        showTabToolTip()
    }

    /// The chat you're in, and what the mark says.
    private func showTabToolTip() {
        window?.tab.toolTip = [chatTitle, shownTabMark.mark?.words].compactMap { $0 }.joined(separator: " — ")
    }

    // MARK: - Old toolbars + debug construction tape

    /// The arrangements the toolbars before autosaved (v1–v6; there's no
    /// toolbar now): forgotten, so no stale item set stays in defaults.
    nonisolated static func forgetOldToolbarConfigurations(_ defaults: UserDefaults = .standard) {
        for version in ["", ".v2", ".v3", ".v4", ".v5", ".v6"] {
            defaults.removeObject(forKey: "NSToolbar Configuration MainWindowToolbar" + version)
        }
    }

    /// Rounds the window's corners in full screen.
    private var screenCorners: ScreenCorners?

    /// DEBUG-only: a faint construction-tape watermark inserted **behind** the
    /// title bar's controls (into the titlebar view), so a debug build is
    /// unmistakable without adding a separate band. It's chrome.
    private func installDebugTapeIfNeeded() {
#if DEBUG
        // The titlebar view is the superview of the standard window buttons; with
        // `titlebarAppearsTransparent` a subview at the back shows through behind
        // the toolbar items. autoresizes to track the titlebar+toolbar height.
        guard let titlebar = window?.standardWindowButton(.closeButton)?.superview else { return }
        // A 5pt-tall hazard stripe pinned to the very top of the titlebar, the
        // window's whole width (which build this is has to be plain at a
        // glance); the cards start below it. Auto Layout so "top" is unambiguous regardless of the titlebar view's coordinate flip.
        let stripe = ConstructionTapeView(frame: .zero)
        stripe.clipsToBounds = true
        stripe.translatesAutoresizingMaskIntoConstraints = false
        titlebar.addSubview(stripe, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            stripe.topAnchor.constraint(equalTo: titlebar.topAnchor),
            stripe.leadingAnchor.constraint(equalTo: titlebar.leadingAnchor),
            stripe.trailingAnchor.constraint(equalTo: titlebar.trailingAnchor),
            stripe.heightAnchor.constraint(equalToConstant: 5),
        ])
#endif
    }

    /// Present the mount-config sheet for first-time workspace setup.
    private func presentMountConfig(for controller: WorkspaceController) {
        guard let host = window?.contentViewController else { return }
        let model = MountConfigModel(
            home: controller.home, root: controller.workspace.rootURL, policy: controller.policy)
        // Weak, both: the sheet's own closures hold them, and a strong `sheet`
        // (sheet → its view → these closures → sheet) kept the sheet, and the
        // workspace's controller with its 1 Hz polls, alive after the window closed.
        weak var sheet: NSViewController?
        let view = MountConfigView(
            model: model,
            confirmTitle: "Create Workspace",
            confirmInfo: "Creates this workspace’s sandbox container with the selected mounts. "
                + "You can change mounts later in Folder Settings ▸ Sandbox.",
            onConfirm: { [weak controller] policy in
                sheet?.dismiss(nil)
                controller?.applyConfiguration(policy: policy)
            },
            onCancel: { sheet?.dismiss(nil) }
        )
        let hosting = NSHostingController(rootView: view)
        sheet = hosting
        host.presentAsSheet(hosting)
    }

    /// ⌘N — create a new session in the current context (same folder + agent).
    func newSession() {
        workspace?.newSessionInCurrentContext()
    }

    /// App quit: kill this window's session processes (no windowWillClose then).
    func prepareForQuit() { detail?.teardown() }

    func newChat(agent: AgentKind = .claude) {
        workspace?.newChatInCurrentContext(agent: agent)
    }

    private(set) lazy var searchFieldEditor: FindPassingFieldEditor = {
        let editor = FindPassingFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        editor.allowsUndo = true
        return editor
    }()

    // The window's parts, for the app's menu commands (and the self-tests).
    var paneTree: PaneTreeController? { detail }
    var inspectorFiles: FilesPaneController? { filesPane }
    var workspaceController: WorkspaceController? { workspace }
    var sidebarList: SidebarListController? { sidebar }

    #if DEBUG
    /// Self-test: the sandbox section — shown, which sandbox, what it says.
    var debugSandboxStatus: (shown: Bool, name: String?, tip: String) {
        (sidebar?.sectionButton(.sandbox) != nil, sectionSandbox?.name, sandboxTip ?? "")
    }
    /// Self-test: the sandbox section's menu titles, after its heading ("" for a separator).
    var debugSandboxMenuTitles: [String] { sectionMenu(.sandbox).items.dropFirst().map { $0.isSeparatorItem ? "" : $0.title } }
    /// Self-test: Inspect, as the sandbox menu does it.
    func debugInspectSandbox() { inspectSandboxFromMenu() }
    /// Self-test: the sandbox section's tooltip (its state and access).
    var debugSandboxAccess: String { sandboxTip ?? "" }
    func debugShowSandboxAccess() -> Bool { showSandboxAccessFromMenu(); return accessPopover?.isShown == true }
    func debugCloseSandboxAccess() { accessPopover?.close(); accessPopover = nil }
    /// Self-test: the access popover's content and its anchor, on screen.
    var debugAccessPopoverFrames: (popover: NSRect, anchor: NSRect)? {
        guard let view = accessPopover?.contentViewController?.view, let pop = view.window,
              let button = sidebar?.sectionButton(.sandbox), let main = button.window else { return nil }
        return (pop.convertToScreen(view.convert(view.bounds, to: nil)), main.convertToScreen(button.convert(button.bounds, to: nil)))
    }
    /// Self-test: collapse or expand Files as a person's click does (animated).
    func debugSetFilesShownAnimated(_ show: Bool) {
        guard let item = filesItem, item.isCollapsed == show else { return }
        NSAnimationContext.runAnimationGroup { _ in item.animator().isCollapsed = !show }
        filesVisibilityChanged()
    }
    /// Self-test: the window has no toolbar.
    var debugHasToolbar: Bool { window?.toolbar != nil }
    /// Self-test: the traffic lights' vertical center, from the window's top.
    var debugTrafficLightsCenterFromTop: CGFloat? {
        guard let window, let close = window.standardWindowButton(.closeButton), let frameView = window.contentView?.superview
        else { return nil }
        let r = close.convert(close.bounds, to: frameView)
        return frameView.bounds.height - r.midY
    }
    /// Self-test: the strips carrying the window's toggles — which pane's has
    /// the sidebar's (sidebar hidden) and which the Files toggle, and whether
    /// that's pressed; and whether Files' header shows.
    var debugWindowCorners: (sidebarToggles: Int, filesToggles: Int, filesOn: Bool, filesHeader: Bool) {
        let strips = (detail?.panes ?? []).compactMap { $0.debugStripView as? PaneStripView }.map(\.debugWindowToggles)
        let header = filesPane.map { isFilesShown && $0.header.window != nil && !$0.header.isHiddenOrHasHiddenAncestor } ?? false
        return (strips.filter(\.sidebar).count, strips.filter(\.files).count, strips.contains { $0.files && $0.filesOn }, header)
    }
    #endif

    // MARK: The desk (View ▸ Just the Chat, Even Sizes, Arrange)

    func splitRight() { detail?.splitFocused(.trailing) }
    func splitDown() { detail?.splitFocused(.bottom) }
    func closePane() { detail?.closeFocused() }
    func focusNextPane() { detail?.focusAdjacent(1) }
    func focusPreviousPane() { detail?.focusAdjacent(-1) }
    func equalizePanes() { detail?.equalize() }

    /// Nothing is beside the chat you're in.
    var isJustTheChat: Bool { detail?.isJustTheChat != false && !isFilesShown }
    var canToggleJustTheChat: Bool {
        guard let detail, let id = detail.currentChat else { return false }
        return !isJustTheChat || filesWereShown || workspace?.appsTitle(of: id) != nil
    }
    /// Files went with the apps, so it comes back with them.
    private var filesWereShown = false

    /// The chat's apps and Files go, or the same ones come back.
    func toggleJustTheChat() {
        guard let detail, let id = detail.currentChat else { return }
        if isJustTheChat {
            let files = filesWereShown
            filesWereShown = false
            if !files || workspace?.session(id: id)?.openCanvases.isEmpty == false { detail.toggleApps(of: id) }
            if files { setFilesShown(true) }
        } else {
            filesWereShown = isFilesShown
            setFilesShown(false)
            if !detail.isJustTheChat { detail.toggleApps(of: id) }
        }
    }

    private var backgroundTasksPanel: BackgroundTasksWindowController?

    /// Window ▸ Background Tasks: every session's background work in this window.
    func showBackgroundTasks() {
        guard let workspace else { return }
        if backgroundTasksPanel == nil {
            backgroundTasksPanel = BackgroundTasksWindowController(
                controller: workspace, title: root.lastPathComponent,
                loadOutput: { [workspace] sid, task in await workspace.backgroundOutput(sid, task) },
                onSelectSession: { [weak self] id in
                    self?.workspace?.selection = .session(id)
                    self?.window?.makeKeyAndOrderFront(nil)
                },
                canStop: { [weak self] sid, _ in self?.detail?.surfaces.chats[sid] != nil },
                stopTask: { [weak self] sid, task in await self?.detail?.surfaces.chats[sid]?.session.stopBackgroundTask(task.id) ?? false })
        }
        backgroundTasksPanel?.window?.takeLook(of: workspace)
        backgroundTasksPanel?.showWindow(nil)
    }

    /// New Claude chat seeded with text/files (Services, Shortcuts); `send`
    /// submits it as soon as the agent is ready.
    /// `place`: the section it starts in (nil: the picked session's).
    func newChat(draft: String, urls: [URL], send: Bool, place: AgentPlace? = nil) {
        guard let session = workspace?.newChatInCurrentContext(place: place) else { return }
        detail?.queueDraft(draft, urls: urls, send: send, for: session.id)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Adopt `prefs` as this window's appearance ("Apply to All" from the
    /// per-root inspector). Persists to this root's config and re-themes live.
    func applyTheme(_ prefs: ThemePreferences) {
        workspace?.theme.prefs = prefs
    }

    /// Sidebar show/hide (⌥1 hides → terminal only, ⌥2 shows; header button toggles).
    func setSidebarCollapsed(_ collapsed: Bool) {
        guard let item = sidebarItem, item.isCollapsed != collapsed else { return }
        item.animator().isCollapsed = collapsed
    }
    func toggleSidebar() { setSidebarCollapsed(!(sidebarItem?.isCollapsed ?? false)) }
    private func updateRail(sidebarHidden: Bool) { rail?.isShown = sidebarHidden && SidebarRail.isOn }

    /// View ▸ Show / Hide Files (⇧⌥⌘0), the title bar's Files button, the
    /// sidebar's own close button: the window's Files sidebar, which follows
    /// the selected session's folder.
    func toggleFiles() { setFilesShown(!isFilesShown) }

    // MARK: Folder Settings

    /// File ▸ Folder Settings… (⇧⌘,): the folder's settings, in a tray beside the desk.
    var isFolderSettingsShown: Bool { folderSettingsItem.map { !$0.isCollapsed } ?? false }

    func toggleFolderSettings() { setFolderSettingsShown(!isFolderSettingsShown) }

    /// Open the tray (on `pane`, else the one used last) or close it: the
    /// desk narrows as it comes and grows back as it goes.
    func setFolderSettingsShown(_ show: Bool, pane: FolderSettingsPane? = nil) {
        guard let item = folderSettingsItem, let tray = folderSettings else { return }
        if show { tray.attach(on: pane) }
        guard item.isCollapsed == show else {
            if show { tray.focus() }
            return
        }
        // Focus in the tray goes back to the desk's pane as it closes.
        if !show, tray.hasFocus { detail?.focusActivePane() }
        if AutomatedRun.isActive || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            item.isCollapsed = !show
            folderSettingsMoved()
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.3
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                item.animator().isCollapsed = !show
            }, completionHandler: { [weak self] in MainActor.assumeIsolated { self?.folderSettingsMoved() } })
        }
    }

    /// The tray has opened (into the window, the keys in it) or closed (its
    /// panes put away).
    private func folderSettingsMoved() {
        guard let tray = folderSettings else { return }
        if isFolderSettingsShown {
            fitInWindow(tray.view)
            tray.focus()
        } else {
            tray.detach()
        }
    }

    func setFilesShown(_ show: Bool) {
        guard let item = filesItem, item.isCollapsed == show else { return }
        // Scripted runs (an offscreen window) don't animate: the split there
        // never gets past the first frame of the expansion.
        if AutomatedRun.isActive { item.isCollapsed = !show } else {
            NSAnimationContext.runAnimationGroup { _ in item.animator().isCollapsed = !show }
        }
        filesVisibilityChanged()
    }

    /// Panes that can't shrink enough leave no room for Files: the split lays
    /// it out past the window's edge. Widen the window by what's missing (as
    /// far as the screen allows) so the sidebar shows.
    private func fitFilesInWindow() {
        guard isFilesShown, let files = filesPane?.view else { return }
        fitInWindow(files)
    }

    /// Widen the window (as far as the screen allows) until `piece`, the
    /// split's last shown piece, is inside it.
    private func fitInWindow(_ piece: NSView) {
        guard let window else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        let overflow = piece.convert(piece.bounds, to: nil).maxX - window.frame.width
        guard overflow > 0.5 else { return }
        var frame = window.frame
        frame.size.width += ceil(overflow)
        if let screen = window.screen?.visibleFrame {
            frame.size.width = min(frame.width, screen.width)
            if frame.maxX > screen.maxX { frame.origin.x = max(screen.minX, screen.maxX - frame.width) }
        }
        window.setFrame(frame, display: true, animate: !AutomatedRun.isActive)
    }

    /// The divider before Files (the split's items: sidebar, desk, Files, Folder Settings).
    private var filesDivider: Int? {
        guard let split, let filesItem,
              let index = split.splitViewItems.firstIndex(of: filesItem), index > 0 else { return nil }
        return index - 1
    }

    /// Where Files is on the desk (nil: it's hidden).
    var filesPosition: CGRect? {
        guard isFilesShown, let card = filesPane?.card else { return nil }
        return detail?.position(ofCard: card)
    }

    /// Files' map: how much of the desk it takes, then the open chat's layouts.
    func filesLayoutItems() -> [NSMenuItem] {
        let now = filesPosition?.width ?? 0
        var items = [("A Third for Files", 1.0 / 3), ("Half for Files", 0.5), ("Two Thirds for Files", 2.0 / 3)].map { title, share in
            let item = NSMenuItem(title) { [weak self] in self?.setFilesShare(share) }
            item.state = abs(now - share) < 0.03 ? .on : .off
            return item.showingImage(DeskMap.image(of: [CGRect(x: 1 - share, y: 0, width: share, height: 1)], filled: 0))
        }
        if case .session(let id)? = workspace?.selection, let layouts = detail?.layoutMenuItems(ofSession: id), !layouts.isEmpty {
            items += [.separator()] + layouts
        }
        return items
    }

    /// Files takes this much of the desk (as far as the panes can give it).
    private func setFilesShare(_ share: CGFloat) {
        guard isFilesShown, let splitView, let detail, let divider = filesDivider else { return }
        let tray = isFolderSettingsShown ? folderSettings?.view : nil
        let end = tray.map { splitView.convert($0.bounds, from: $0).minX } ?? splitView.bounds.width
        let desk = end - splitView.convert(detail.view.bounds, from: detail.view).minX
        splitView.setPosition(end - desk * share, ofDividerAt: divider)
    }

    /// View ▸ File Tree / Diff Column: that column of the Files sidebar,
    /// showing the sidebar too if it's hidden.
    func toggleFileTree() {
        guard let files = filesPane else { return }
        if !isFilesShown { files.setTreeShown(true); return setFilesShown(true) }
        files.toggleTree()
    }
    func toggleDiffColumn() {
        guard let files = filesPane else { return }
        if !isFilesShown { files.setDiffColumnShown(true); return setFilesShown(true) }
        files.toggleDiffColumn()
    }
    var isFileTreeShown: Bool { isFilesShown && filesPane?.isTreeShown == true }
    var isDiffColumnShown: Bool { isFilesShown && filesPane?.isDiffColumnShown == true }

    /// A Files column showed or hid: the sidebar needs at least this much now
    /// (growing into the panes, and the window, if it's narrower).
    private func filesMinimumWidthChanged(_ width: CGFloat) {
        guard let filesItem else { return }
        filesItem.minimumThickness = width
        guard isFilesShown, let files = filesPane?.view, files.frame.width < width - 0.5,
              let split else { return }
        let view = split.splitView
        guard let divider = filesDivider else { return }
        view.setPosition(files.convert(files.bounds, to: view).maxX - width - view.dividerThickness, ofDividerAt: divider)
        fitFilesInWindow()
    }

    /// The Files sidebar showed or hid (however it happened): the toggle's
    /// pressed state, its header in the title bar, the window's saved state,
    /// and the folder it shows.
    private func filesVisibilityChanged() {
        let shown = isFilesShown
        // The top-right strip's Files toggle shows it pressed.
        detail?.filesShown = shown
        sidebar?.refreshApps()
        UserDefaults.standard.set(shown, forKey: filesVisibleKey)
        syncFilesRoot()
        // Once it has expanded (and been laid out), make sure it's in the window.
        if shown {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.fitFilesInWindow()
            }
        }
    }

    /// A pane's branch crumb or a chat's file link: the Files sidebar (shown
    /// if it isn't) with just the changes, or `url` open (at `line`).
    func showInFiles(_ url: URL? = nil, line: Int? = nil, changesOnly: Bool = false) {
        setFilesShown(true)
        guard let files = filesPane else { return }
        if changesOnly { files.showChanges() }
        guard let url else { return }
        if let line { files.editor.open(url, line: line, highlight: "") } else { files.open(url) }
    }

    /// File ▸ Open Quickly (⇧⌘O) when no Files surface has focus: the Files
    /// sidebar, shown if needed.
    func openQuickly() {
        if let item = filesItem, !item.isCollapsed, let files = filesPane { return files.openQuickly(nil) }
        setFilesShown(true)
        // After the inspector's expand animation, so the popover anchors in place.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.filesPane?.openQuickly(nil)
        }
    }

    private func syncFilesRoot() {
        // Put away, it doesn't watch the folder (shown again, it catches up).
        filesPane?.tree.isWatching = filesItem?.isCollapsed == false
        guard let workspace, let filesItem, !filesItem.isCollapsed else { return }
        var folder = workspace.rootURL
        var agent = workspace.primaryAgent
        var onMac = workspace.defaultPlace.isMac
        if case .session(let id) = workspace.selection, let s = workspace.session(id: id) {
            folder = URL(fileURLWithPath: s.workdir)
            agent = s.containerAgentKind
            onMac = workspace.runsOnMac(s)
        }
        // On this Mac a session sees every file: there's no sandbox to speak of.
        filesPane?.setRoot(folder, access: onMac ? nil : workspace.sandboxAccess(for: folder, agent: agent))
    }

    /// ⇧⌘F / the sidebar: search this workspace's open sessions and
    /// the past conversations that can be restored into it.
    func showSearch(preferredFolder: UUID? = nil) {
        guard let workspace else { return }
        let search = searchWindow ?? SearchWindowController(workspace: workspace, mainWindow: window)
        searchWindow = search
        search.preferredFolder = preferredFolder
        search.show()
    }


    /// ⌘, — Sandshell Settings (the app's; this folder's are its Folder Settings, ⇧⌘,).
    func showSettings() {
        SettingsWindowController.show(folder: workspace)
    }

    /// Cycle the selected session (`+1` next / `-1` previous) through the ones
    /// the sidebar lists: filtered, and in the order it shows them.
    func cycleSession(_ delta: Int) {
        workspace?.selectAdjacentSession(delta, in: sidebar?.displayedSessionIDs ?? [])
    }

    /// Navigate to a session by ID. Returns true if this window owns the session.
    /// Used by notification taps to jump back to the finished session.
    @discardableResult
    func selectSession(_ id: UUID) -> Bool {
        guard workspace?.session(id: id) != nil else { return false }
        workspace?.selection = .session(id)
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    // MARK: Moving a session to another section

    /// "Continue on This Mac…", "Continue in Sandbox…": one for each section
    /// the session could move to, the account named when that's what differs.
    func moveItems(for id: UUID) -> [NSMenuItem] {
        guard let workspace, let session = workspace.session(id: id) else { return [] }
        let here = workspace.place(of: session)
        let targets = workspace.moveTargets(session)
        return targets.map { place in
            let alone = place.runner != here.runner && targets.count { $0.runner == place.runner } == 1
            let title = Self.moveTitle(place.runner, account: alone ? nil : workspace.accountTitle(place).text)
            return NSMenuItem(title + "…", symbol: place.runner.symbolName) { [weak self] in self?.continueSession(id, in: place) }
        }
    }

    nonisolated static func moveTitle(_ runner: AgentRunner, account: String?) -> String {
        (runner == .mac ? "Continue on This Mac" : "Continue in Sandbox") + (account.map { " as \($0)" } ?? "")
    }

    /// Continue a session in another section, once its person has seen what
    /// that changes.
    func continueSession(_ id: UUID, in place: AgentPlace) {
        guard let workspace, let session = workspace.session(id: id), workspace.moveTargets(session).contains(place) else {
            return NSSound.beep()
        }
        let name = workspace.displayName(of: session)
        guard !SessionSurfaces.live.contains(where: { $0.pending.contains(id) }) else {
            return Alerts.inform("“\(name)” is still starting", "Move it once it’s up.", in: window)
        }
        let here = workspace.place(of: session)
        let question = Self.moveQuestion(
            name, from: here.runner, to: place.runner,
            account: session.agent == .claude ? workspace.accountTitle(place).text : nil,
            changesAccount: workspace.claudeHome(of: here) != workspace.claudeHome(of: place),
            working: SessionRowStatus.state(of: workspace.runtime(id)) == .working)
        Task { @MainActor [weak self] in
            guard let self, await Alerts.confirm(question.title, question.info, confirm: question.button, in: self.window) else { return }
            // Whichever window runs it lets go of it; it starts in its new section.
            var leftover: String?
            for surfaces in SessionSurfaces.live where surfaces.isRunning(id) { leftover = surfaces.end(id) ?? leftover }
            workspace.move(id, to: place, leftover: leftover)
            self.selectSession(id)
        }
    }

    /// What moving a session asks: what it can reach there, whose Claude it
    /// is (`account`; nil: not a Claude session), whether its history goes to
    /// another account's folder, and what stops.
    nonisolated static func moveQuestion(_ name: String, from: AgentRunner, to: AgentRunner, account: String?, changesAccount: Bool,
                                         working: Bool) -> (title: String, info: String, button: String) {
        var info = "It starts again there, with its history."
        if from != to {
            info += to == .mac ? " On this Mac it runs as you and can open anything you can, not just the folders you shared."
                : " In the sandbox it can only reach the folders you shared."
        }
        if let account {
            info += " Claude there is \(account)."
            if changesAccount { info += " This conversation moves to that account, and what’s in it is sent to Claude as that account from then on." }
        }
        if working { info += "\n\nWhat it’s doing now stops." }
        if from == to, let account { return ("Continue “\(name)” as \(account)?", info, "Continue") }
        return to == .mac ? ("Continue “\(name)” on this Mac?", info, "Continue on This Mac")
            : ("Continue “\(name)” in the sandbox?", info, "Continue in Sandbox")
    }

    /// Whether the session runs in this window (its terminal or chat is up or
    /// starting); another window on the folder only shows it's open elsewhere.
    func isRunning(_ id: UUID) -> Bool { detail?.surfaces.isRunning(id) ?? false }

    /// Whether `window` is this window or one opened for it — its Search or
    /// Background Tasks window, or a sheet or popover on one —
    /// so the app's menus act on this workspace while it is key.
    func owns(_ window: NSWindow) -> Bool {
        guard let main = self.window else { return false }
        var window = window
        while let parent = window.sheetParent ?? window.parent { window = parent }
        return window === main || window === searchWindow?.window || window === backgroundTasksPanel?.window
    }

    var sidebarController: SidebarListController? { sidebar }

    func reopenClosedSession() {
        if workspace?.reopenLastClosed() == nil { NSSound.beep() }
    }
    var canReopenClosedSession: Bool { !(workspace?.recentlyClosed.isEmpty ?? true) }
    var isSidebarCollapsed: Bool { sidebarItem?.isCollapsed ?? false }
    var isFilesShown: Bool { !(filesItem?.isCollapsed ?? true) }
    /// What ⌘W would close here: a session, or the window.
    var closesSession: Bool {
        if case .session? = workspace?.selection { true } else { false }
    }

    /// A chat's canvas has the focus: ⌘W closes it, not the chat.
    var closesCanvas: Bool { detail?.focused?.boardOwner != nil }

    /// ⌘W closes the canvas in focus, else the selected session, falling back
    /// to closing the window.
    func closeSessionOrWindow() {
        if closesCanvas {
            closePane()
        } else if let workspace, case let .session(id) = workspace.selection {
            workspace.closeSession(id)
        } else {
            window?.performClose(nil)
        }
    }

    @discardableResult
    func insertExternalItems(_ urls: [URL]) -> Bool {
        detail?.insertExternalItems(urls) ?? false
    }

    func scriptingStatus() -> WindowScriptStatus {
        let selection: String? = switch workspace?.selection {
        case .session(let id)?: "session:\(id.uuidString)"
        case nil: nil
        }
        let sessions = workspace?.orderedSessions.map { session -> SessionScriptStatus in
            let rt = workspace?.runtime(session.id)
            return SessionScriptStatus(
                id: session.id.uuidString,
                name: workspace?.displayName(of: session) ?? session.displayName,
                agent: session.agent.rawValue,
                workdir: session.workdir,
                status: rt?.status == .working ? "working" : "ready",
                isLive: rt?.isLive ?? false,
                isUnread: rt?.isUnread ?? false,
                workSeconds: rt?.liveWorkSeconds() ?? 0,
                transcriptID: session.transcriptID,
                backgroundRunning: workspace?.runningBackgroundTasks(session.id) ?? 0)
        } ?? []
        return WindowScriptStatus(
            root: root.path,
            title: Self.tabTitle(root, instanceIndex: instanceIndex),
            isKey: window?.isKeyWindow ?? false,
            selection: selection,
            sessions: sessions,
            sidebarSessionIDs: sidebar?.displayedSessionIDs.map(\.uuidString) ?? [],
            isBuilding: workspace?.isBuilding ?? false,
            activity: workspace?.activity,
            emptyState: sidebar?.emptyStateText)
    }
}

/// A window whose traffic-light buttons center at a given depth from its top
/// (the panes' strips' band: there's no toolbar to set it). AppKit re-lays out
/// the standard buttons on every layout pass, so we re-apply it after each.
final class TrafficLightInsetWindow: NSWindow {
    /// Where ours are: in a card's title bar when one is at the window's corner
    /// (it starts 3 pt down), as deep as AppKit's title bar lets them be.
    static let lightsCenter: CGFloat = 21
    /// The buttons' vertical center, in points from the window's top (nil: AppKit's own).
    var trafficLightCenterFromTop: CGFloat? { didSet { layoutTrafficLights() } }

    private static let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    private var positioning = false
    /// Where files dropped on the window go now (nil: nowhere).
    var fileDrop: (() -> FileDrop?)?
    /// The drop a drag of files over the window is showing.
    fileprivate var fileDragShown: FileDrop?

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        layoutTrafficLights()
        layoutTabs()
    }

    // MARK: The tabs, on the traffic lights' row

    /// macOS's tab bar while the window has one (it adds it as a title bar
    /// accessory, again each time the window joins other tabs).
    private weak var tabBar: NSTitlebarAccessoryViewController?
    /// The tabs are taller in full screen, once they're there.
    private var tabsResize: AnyCancellable?
    /// Behind the tabs in a row of their own, where macOS has a grey (beside the
    /// traffic lights it's the content's row that shows).
    var tabRowColor: NSColor? { didSet { if tabRowColor != oldValue { layoutTabs() } } }
    /// The tabs' row: its middle, from the window's top (the lights, the tabs
    /// and the buttons at its ends), and the room the tabs leave for each end.
    static let tabRowCenter: CGFloat = 19
    private static let tabsLeading: CGFloat = 112, tabsTrailing: CGFloat = 40

    /// The buttons at the row's ends: the sidebar's beside the traffic lights,
    /// Folder Settings' after the tabs, on the side it opens on. The row is the
    /// window's, so they're for whichever folder's tab is in front.
    private(set) lazy var sidebarButton = TabRowButton("sidebar.left", id: "tab-row-sidebar") { [weak self] in self?.onToggleSidebar?() }
    private(set) lazy var settingsButton = TabRowButton("sidebar.right", id: "tab-row-folder-settings") { [weak self] in self?.onToggleSettings?() }
    var onToggleSidebar: (() -> Void)?
    var onToggleSettings: (() -> Void)?

    /// The buttons are there only with the tabs beside the traffic lights
    /// (otherwise they're at the sidebar's top).
    var hasTabRow = false {
        didSet {
            guard hasTabRow != oldValue else { return }
            for button in [sidebarButton, settingsButton] {
                if hasTabRow {
                    button.layoutAttribute = button === sidebarButton ? .left : .right
                    // (Before the tab bar: the first on the right is at the edge.)
                    insertTitlebarAccessoryViewController(button, at: 0)
                } else if let index = titlebarAccessoryViewControllers.firstIndex(where: { $0 === button }) {
                    removeTitlebarAccessoryViewController(at: index)
                }
            }
            layoutTabs()
        }
    }

    /// It would go in a row of its own under the title bar; on the title bar's
    /// trailing side it's in the traffic lights' row. In full screen, where
    /// that row is put away, it's macOS's own row.
    override func addTitlebarAccessoryViewController(_ child: NSTitlebarAccessoryViewController) {
        if child.layoutAttribute == .bottom || child === tabBar {
            tabBar = child
            child.layoutAttribute = tabsHaveOwnRow || styleMask.contains(.fullScreen) ? .bottom : .right
            sizeTabs(child)   // (AppKit makes room for it as wide as it is when added)
        }
        super.addTitlebarAccessoryViewController(child)
        if child === tabBar, let tabs = child.view.subviews.first {
            tabs.postsFrameChangedNotifications = true
            tabsResize = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: tabs).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutTabs() }
            }
        }
        layoutTabs()
        if child === tabBar { tabBarMoved() }
    }

    override func removeTitlebarAccessoryViewController(at index: Int) {
        let isTabBar = titlebarAccessoryViewControllers.indices.contains(index) && titlebarAccessoryViewControllers[index] === tabBar
        super.removeTitlebarAccessoryViewController(at: index)
        if isTabBar { tabBarMoved() }
    }

    /// The tab bar came or went. (Beside the traffic lights it takes no height,
    /// so nothing else of the window's says so.)
    var onTabBarMove: (() -> Void)?
    /// Once AppKit is done with it.
    private func tabBarMoved() { Task { @MainActor [weak self] in self?.onTabBarMove?() } }

    private var tabsHaveOwnRow = false
    /// Going into full screen, or back out of it. (AppKit looks at where an
    /// accessory goes only as it's added.)
    func placeTabs(inFullScreen: Bool) {
        tabsHaveOwnRow = inFullScreen
        guard let tabBar, tabBar.layoutAttribute != (inFullScreen ? .bottom : .right),
              let index = titlebarAccessoryViewControllers.firstIndex(where: { $0 === tabBar }) else { return }
        removeTitlebarAccessoryViewController(at: index)
        addTitlebarAccessoryViewController(tabBar)
    }

    /// Where they go once it's in full screen or out of it. A tab behind the one
    /// in front isn't told when they leave it together: it would keep its row.
    func keepTabs(inFullScreen: Bool) {
        tabsHaveOwnRow = inFullScreen
        guard let tabBar, tabBar.layoutAttribute != (inFullScreen ? .bottom : .right) else { return }
        // (Not in the middle of the layout that asks.)
        Task { @MainActor [weak self] in
            guard let self, self.tabsHaveOwnRow == inFullScreen else { return }
            self.placeTabs(inFullScreen: inFullScreen)
        }
    }

    /// The tabs take the row's width after the lights, centered on them. (Theirs
    /// is a view that leaves room below itself, for a row of its own.) In full
    /// screen, all of a row that macOS keeps as high as a title bar, though it
    /// makes the tabs taller once they're there: centered between the screen's
    /// edge and the page, they're whole at either height.
    func layoutTabs() {
        guard let tabBar, tabBar.parent != nil || titlebarAccessoryViewControllers.contains(tabBar) else { return }
        sizeTabs(tabBar)
    }

    private func sizeTabs(_ tabBar: NSTitlebarAccessoryViewController) {
        let view = tabBar.view, isBeside = tabBar.layoutAttribute == .right
        let tabs = view.subviews.first
        let size = NSSize(width: isBeside ? max(100, frame.width - Self.tabsLeading - Self.tabsTrailing) : frame.width,
                          height: DeskWindowContent.titleBarHeight)
        if view.frame.size != size {
            // (Each sized by itself: the tabs would stretch with the row.)
            view.autoresizesSubviews = false
            view.setFrameSize(size)
            view.autoresizesSubviews = true
            if let tabs { tabs.setFrameSize(NSSize(width: size.width, height: Self.height(of: tabs) ?? tabs.frame.height)) }
        }
        view.wantsLayer = true
        view.layer?.backgroundColor = isBeside ? nil : tabRowColor?.cgColor
        if !isBeside { Self.titleBarBackground(behind: view)?.clipsToBounds = true }
        let lower = isBeside ? Self.tabRowCenter - DeskWindowContent.titleBarHeight / 2 : DeskWindowContent.fullScreenGap / 2
        let gap = tabs.map { $0.frame.midY - size.height / 2 + lower } ?? 0
        if view.bounds.origin.y != gap { view.setBoundsOrigin(NSPoint(x: 0, y: gap)) }
    }

    /// macOS's background behind the title bar and the tabs' row. In full screen
    /// it has a hairline just below itself, whatever the window's separator
    /// style: clipped, it's gone.
    static func titleBarBackground(behind view: NSView) -> NSView? {
        sequence(first: view, next: \.superview).lazy.compactMap { part in
            part.superview?.subviews.first { NSStringFromClass(type(of: $0)) == "NSTitlebarBackgroundView" }
        }.first
    }

    /// The height the tabs ask for.
    private static func height(of tabs: NSView) -> CGFloat? {
        tabs.constraints.first { $0.isActive && $0.firstItem === tabs && $0.firstAttribute == .height && $0.secondItem == nil }?.constant
    }

    private func layoutTrafficLights() {
        guard let depth = trafficLightCenterFromTop, !positioning,
              let titlebar = standardWindowButton(.closeButton)?.superview else { return }
        positioning = true
        defer { positioning = false }
        // The titlebar view is non-flipped (origin at bottom-left) and runs to
        // the window's top; a button deeper than it would be clipped.
        let midY = titlebar.bounds.height - depth
        for type in Self.buttonTypes {
            guard let button = standardWindowButton(type) else { continue }
            let y = max(0, (midY - button.frame.height / 2).rounded())
            if button.frame.origin.y != y { button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: y)) }
        }
    }
}

/// A button at an end of the tabs' row: a title bar accessory, as macOS's tab
/// bar beside it is.
final class TabRowButton: NSTitlebarAccessoryViewController {
    let button: SidebarIconButton
    private let action: () -> Void

    init(_ symbol: String, id: String, _ action: @escaping () -> Void) {
        button = SidebarIconButton(symbolName: symbol, configuration: .role(.body), accessibilityDescription: "")
        self.action = action
        super.init(nibName: nil, bundle: nil)
        button.setAccessibilityIdentifier(id)
        button.target = self
        button.action = #selector(clicked)
        button.contentTintColor = .secondaryLabelColor
        button.hoverBackgroundColor = .quaternaryLabelColor
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let side: CGFloat = 26, height = DeskWindowContent.titleBarHeight
        view = NSView(frame: NSRect(x: 0, y: 0, width: side + 8, height: height))
        // (From the top, which is the window's: the row goes on below the title bar.)
        button.frame = NSRect(x: 4, y: height - TrafficLightInsetWindow.tabRowCenter - side / 2, width: side, height: side)
        button.autoresizingMask = .minYMargin
        view.addSubview(button)
    }

    @objc private func clicked() { action() }

    /// What a click does now; `isOn`: what it shows is there.
    func show(_ label: String, keys: String, isOn: Bool = false) {
        button.toolTip = "\(label) (\(keys))"
        button.setAccessibilityLabel(label)
        button.contentTintColor = isOn ? .labelColor : .secondaryLabelColor
        button.restingBackgroundColor = isOn ? .quaternaryLabelColor : .clear
    }
}

// MARK: - Files dropped anywhere

/// Files dropped on the window, on nothing that takes them itself (the
/// sidebar's header, the Files pane's chrome, a canvas, a pane between
/// sessions…), go to its current session: a chat attaches them, a terminal
/// types their paths. What does take files keeps its own meaning: a sidebar
/// row is that session's, the Files tree copies into a folder, a pane is its
/// session's, the composer attaches.
extension TrafficLightInsetWindow {
    /// Where files dropped on the window go: `highlight` shows (or clears)
    /// where they'd land, `drop` takes them.
    struct FileDrop {
        let highlight: (Bool) -> Void
        let drop: ([URL]) -> Void
    }

    @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { fileDragMoved(sender) }
    @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { fileDragMoved(sender) }
    @objc func draggingExited(_ sender: NSDraggingInfo?) { endFileDrag() }
    @objc func concludeDragOperation(_ sender: NSDraggingInfo?) { endFileDrag() }

    @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { endFileDrag() }
        guard let urls = sender.draggingPasteboard.draggedFileURLs, let target = fileDrop?() else { return false }
        target.drop(urls)
        return true
    }

    private func fileDragMoved(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.draggedFileURLs != nil, let target = fileDrop?() else {
            endFileDrag()
            return []
        }
        if fileDragShown == nil {
            target.highlight(true)
            fileDragShown = target
        }
        return .copy
    }

    private func endFileDrag() {
        fileDragShown?.highlight(false)
        fileDragShown = nil
    }
}

extension NSPasteboard {
    /// The files a drag carries; nil: none.
    var draggedFileURLs: [URL]? {
        let urls = readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }
}

extension NSView {
    /// Where a drag of files goes that this view can't use: the nearest view
    /// around it that takes files (its pane), else the window.
    func forwardFileDrag(_ sender: NSDraggingInfo?) -> FileDragRelay? {
        guard let sender, sender.draggingPasteboard.availableType(from: [.fileURL, .tiff, .png]) != nil else { return nil }
        var outer = superview
        while let view = outer {
            if view.registeredDraggedTypes.contains(.fileURL) { return .view(view) }
            outer = view.superview
        }
        return (window as? TrafficLightInsetWindow).map { .window($0) }
    }
}

/// A drag handed on (`NSView.forwardFileDrag`).
@MainActor enum FileDragRelay {
    case view(NSView)
    case window(TrafficLightInsetWindow)

    func entered(_ sender: NSDraggingInfo) -> NSDragOperation {
        switch self {
        case .view(let v): v.draggingEntered(sender)
        case .window(let w): w.draggingEntered(sender)
        }
    }
    func updated(_ sender: NSDraggingInfo) -> NSDragOperation {
        switch self {
        case .view(let v): v.draggingUpdated(sender)
        case .window(let w): w.draggingUpdated(sender)
        }
    }
    func exited(_ sender: NSDraggingInfo?) {
        switch self {
        case .view(let v): v.draggingExited(sender)
        case .window(let w): w.draggingExited(sender)
        }
    }
    func perform(_ sender: NSDraggingInfo) -> Bool {
        switch self {
        case .view(let v): v.performDragOperation(sender)
        case .window(let w): w.performDragOperation(sender)
        }
    }
    func conclude(_ sender: NSDraggingInfo?) {
        switch self {
        case .view(let v): v.concludeDragOperation(sender)
        case .window(let w): w.concludeDragOperation(sender)
        }
    }
}

/// A web view (a chat's transcript, a canvas page) that passes drags of
/// files on to its pane, or the window, rather than take them itself:
/// WebKit would accept them and do nothing.
class FileDropForwardingWebView: WKWebView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwardFileDrag(sender)?.entered(sender) ?? super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwardFileDrag(sender)?.updated(sender) ?? super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let relay = forwardFileDrag(sender) { relay.exited(sender) } else { super.draggingExited(sender) }
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        forwardFileDrag(sender)?.perform(sender) ?? super.performDragOperation(sender)
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let relay = forwardFileDrag(sender) { relay.conclude(sender) } else { super.concludeDragOperation(sender) }
    }
}

// MARK: - Edit ▸ Find (⌘F) in the open chat

/// The window answers Find for whatever in it doesn't (the page's composer,
/// the transcript, the sidebar, a canvas); the Files editor, a terminal and a
/// subagent's window have their own.
extension MainWindowController: NSMenuItemValidation {
    override func performTextFinderAction(_ sender: Any?) {
        paneTree?.chatToSearch?.performTextFinderAction(sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(performTextFinderAction(_:)) || paneTree?.chatToSearch != nil
    }
}

/// The sidebar search field's editor. A text view says it does Find even as a
/// field's editor, where it can't, and ⌘F would end there: it passes it on.
final class FindPassingFieldEditor: NSTextView {
    override func responds(to selector: Selector!) -> Bool {
        selector != #selector(performTextFinderAction(_:)) && super.responds(to: selector)
    }
}

extension MainWindowController: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmUnsavedFiles() }

    func windowDidBecomeKey(_ notification: Notification) { onBecomeKey?() }

    /// Its sheets are light or dark as it is.
    func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
        sheet.appearanceSource = window
        return rect
    }

    /// The tab bar's +: another folder, as a tab here.
    override func newWindowForTab(_ sender: Any?) { onNewTab?() }

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        (client as? NSView)?.superview is SidebarSearchField ? searchFieldEditor : nil
    }

    /// Unsaved edits in the Files inspector: Save / Discard /
    /// Cancel for each (false = the person cancelled).
    func confirmUnsavedFiles() -> Bool {
        filesPane?.confirmClose() ?? true
    }

    /// Tear down this window's terminals (kills their `sbx exec` + removes temp
    /// scripts), close its Settings, Search and status windows, and let
    /// `AppDelegate` forget it.
    /// (Not called at quit: the windows and their layouts come back at launch.)
    func windowWillClose(_ notification: Notification) {
        workspace?.windowClosed()
        detail?.teardown()
        // An extra window's layout goes with it, so a later window taking its
        // index starts fresh; the folder's first window keeps its layout for
        // the next time the folder opens.
        if instanceIndex > 0 { detail?.forgetLayout() }
        searchWindow?.close()
        sidebar?.closeAuxiliaryWindows()
        if let window { SettingsWindowController.close(for: window) }
        backgroundTasksPanel?.close()   // it shows (and stops) this window's sessions
        backgroundTasksPanel = nil
        onClose?()
    }
}

// MARK: - Sections (each one's menu: its sandbox, its sign-in)

extension MainWindowController {
    /// The sandbox section's sandbox: its container's name and agent (nil: the
    /// folder has no sandbox section).
    private var sectionSandbox: (name: String, agent: AgentKind)? {
        guard let workspace, workspace.uses(.sandbox) else { return nil }
        let agent = workspace.sandboxAgent
        return (workspace.containerName(for: agent), agent)
    }

    /// What hovering the sandbox section's heading says.
    var sandboxTip: String? {
        guard let workspace, let box = sectionSandbox else { return nil }
        let state = SidebarSection.state(workspace.containerPhases[box.agent]).title.lowercased()
        let folder = switch sandboxAccess?.mode {
        case .readWrite: " · reads and writes the folder"
        case .readOnly: " · reads the folder"
        case .notShared: " · can’t see the folder"
        case nil: ""
        }
        return "Sandbox “\(box.name)” (\(state))\(folder)"
    }

    /// Sandbox ▸ Stop: the focused session's process in its sandbox.
    @objc private func stopFromToolbar() {
        guard let workspace, let box = sectionSandbox else { return }
        if workspace.containerPhases[box.agent] == .stopped {
            return workspace.startSandbox(box.name) { [weak self] in self?.restartSessions(inSandboxOf: box.agent) }
        }
        let live = workspace.liveSessionCount(inSandboxOf: box.agent)
        guard live == 0 || Alerts.confirm("Stop the sandbox “\(box.name)”?",
                                          "\(live == 1 ? "The session" : "All \(live) sessions") running in it will stop.",
                                          confirm: "Stop Sandbox", destructive: true) else { return }
        workspace.stopSandbox(box.name)
    }
    /// Sandbox ▸ Restart: the sandbox stopped and started again, then the
    /// sessions this window shows in it.
    @objc private func restartSandboxFromMenu() {
        guard let workspace, let box = sectionSandbox else { return }
        let live = workspace.liveSessionCount(inSandboxOf: box.agent)
        guard live == 0 || Alerts.confirm("Restart the sandbox “\(box.name)”?",
                                          "\(live == 1 ? "The session" : "All \(live) sessions") running in it will stop; "
                                          + "the ones in this window start again.",
                                          confirm: "Restart Sandbox") else { return }
        workspace.restartSandbox(box.name) { [weak self] in self?.restartSessions(inSandboxOf: box.agent) }
    }

    /// Sandbox ▸ Rebuild: the sandbox made again from its image and the
    /// workspace's kits. First looks for what was added in it since it was
    /// made, and offers to keep that as a kit (installed again on the new one).
    @objc private func rebuildFromToolbar() {
        guard let workspace, let box = sectionSandbox else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let found: Result<SandboxChanges, Error>
            do { found = .success(try await SbxClient.shared.readChanges(inSandbox: box.name)) } catch { found = .failure(error) }
            self.sidebar?.refreshSections()
            let live = workspace.liveSessionCount(inSandboxOf: box.agent)
            var info = "It’s made again from its image and the workspace’s kits"
                + (live == 0 ? "." : "; \(live == 1 ? "the session" : "all \(live) sessions") running in it stop.")
            var buttons = ["Rebuild", "Cancel"]
            switch found {
            case .success(let changes) where !changes.isEmpty:
                info += "\n\nAdded since it was made: \(changes.summary). Keep them as a kit, so the new sandbox "
                    + "(and any later rebuild) has them too?"
                if !changes.notes.isEmpty { info += "\n\nNot capturable: \(changes.notes.prefix(4).joined(separator: "; "))" }
                buttons = ["Keep as Kit & Rebuild", "Rebuild Without", "Cancel"]
            case .success(let changes):
                info += "\n\nNothing was added in it since it was made."
                if !changes.notes.isEmpty { info += "\n\nNot capturable: \(changes.notes.prefix(4).joined(separator: "; "))" }
            case .failure(let error):
                info += "\n\nCouldn’t check what was added in it: \(error.localizedDescription)"
            }
            let answer = await Alerts.choose("Rebuild the sandbox “\(box.name)”?", info, buttons: buttons, in: self.window)
            guard buttons.indices.contains(answer), buttons[answer] != "Cancel" else { return }
            if buttons[answer] == "Keep as Kit & Rebuild", case .success(let changes) = found {
                do { try await workspace.captureChangesAsKit(changes, for: box.agent) } catch {
                    return Alerts.inform("Couldn’t save the kit", error.localizedDescription, style: .warning, in: self.window)
                }
            }
            workspace.rebuildContainer(for: box.agent, force: true)
        }
    }

    /// The sandbox's details, and what was added in it (with Keep as Kit).
    @objc private func inspectSandboxFromMenu() {
        guard let workspace, let box = sectionSandbox else { return }
        SandboxInspectWindowController.show(sandbox: box.name, agent: box.agent, workspace: workspace, near: window)
    }

    /// Who's signed in somewhere is newly known: the sidebar's headings say it.
    func accountsChanged() { sidebar?.refreshSections() }

    /// A section's ••• menu: whose it is and where, its sandbox's controls,
    /// its sign-in, and removing it.
    func sectionMenu(_ place: AgentPlace) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let workspace else { return menu }
        let title = workspace.accountTitle(place).text
        menu.addItem(.sectionHeader(title: "\(title) · \(place.runner.placeTitle)"))
        if !place.isMac, let box = sectionSandbox {
            let phase = workspace.containerPhases[box.agent]
            let stopped = phase == .stopped, made = stopped || phase == .running
            let busy = workspace.sandboxBusy.contains(box.name)
            func add(_ title: String, _ action: Selector, symbol: String, enabled: Bool = true) {
                let item = NSMenuItem(title, action: action, target: self, symbol: symbol)
                item.isEnabled = enabled && !busy
                menu.addItem(item)
            }
            add("Inspect…", #selector(inspectSandboxFromMenu), symbol: "info.circle", enabled: made)
            add("Folder Access…", #selector(showSandboxAccessFromMenu), symbol: "lock.open")
            add("Keep What Was Added as a Kit…", #selector(inspectSandboxFromMenu), symbol: "shippingbox", enabled: made)
            menu.addItem(.separator())
            add(stopped ? "Start" : "Stop", #selector(stopFromToolbar), symbol: stopped ? "play.fill" : "stop.fill", enabled: made)
            add("Restart", #selector(restartSandboxFromMenu), symbol: "arrow.clockwise", enabled: phase == .running)
            add("Rebuild…", #selector(rebuildFromToolbar), symbol: "hammer", enabled: made)
            menu.addItem(.separator())
            // A folder with a Claude account of its own in its sandbox takes an API key there (`sandboxNote`).
            if workspace.claudeAccount == nil {
                let claude = workspace.containerName(for: .claude)
                let signIn = NSMenuItem("Sign In Again for All Sandboxes…", symbol: "person.crop.circle") { [weak self] in
                    self?.signInToClaude(account: nil, sandbox: claude)
                }
                signIn.isEnabled = workspace.containerPhases[.claude] == .running
                signIn.toolTip = "sbx keeps one Claude sign-in for all your sandboxes: this changes it in every one of them."
                menu.addItem(signIn)
            }
        } else if place.isMac {
            menu.addItem(NSMenuItem(ClaudeAccounts.email(place.account, home: workspace.home) == nil ? "Sign In…" : "Sign In Again…",
                                    symbol: "person.crop.circle") { [weak self] in
                self?.signInToClaude(account: place.account)
            })
            menu.addItem(.separator())
        }
        let remove = NSMenuItem("Remove from This Folder…", symbol: "minus.circle") { [weak self] in self?.removeSection(place) }
        remove.isEnabled = workspace.places.count > 1
        menu.addItem(remove)
        return menu
    }

    /// Remove a section, asking first when it has sessions to close.
    private func removeSection(_ place: AgentPlace) {
        guard let workspace else { return }
        let count = workspace.sessions(in: place).count
        let question = Self.removeQuestion(workspace.accountTitle(place).text, place: place, sessions: count)
        Task { @MainActor [weak self] in
            if count > 0 {
                guard let self, await Alerts.confirm(question.title, question.info, confirm: "Remove", in: self.window) else { return }
            }
            workspace.removeSection(place)
        }
    }

    nonisolated static func removeQuestion(_ account: String, place: AgentPlace, sessions: Int) -> (title: String, info: String) {
        // (Search looks in this Mac's own conversations, not a named account's: xmas-sandshell-glwm.)
        let kept = place.account == nil ? "find them again with Search Sessions (⇧⌘F)." : "add the account again and Reopen Closed Session (⇧⌘T) brings them back."
        return ("Remove “\(account) · \(place.runner.placeTitle)” from this folder?",
                "\(sessions == 1 ? "Its session closes" : "Its \(sessions) sessions close"). "
                    + (place.isMac ? "The account stays signed in, and their conversations are kept: "
                        : "The sandbox stays as it is, and their conversations are kept: ") + kept)
    }

    /// What the sandbox section's sandbox can do with the picked session's
    /// folder (else this folder).
    private var sandboxAccess: SandboxAccess? {
        guard let workspace, let box = sectionSandbox else { return nil }
        var folder = workspace.rootURL
        if case .session(let id) = workspace.selection, let session = workspace.session(id: id), !workspace.runsOnMac(session) {
            folder = URL(filePath: session.workdir, directoryHint: .isDirectory)
        }
        return workspace.sandboxAccess(for: folder, agent: box.agent)
    }
    /// An account's Folder Access…: under its heading.
    @objc private func showSandboxAccessFromMenu() {
        // (Asked for from the rail while another account's chats show: the sidebar itself.)
        guard let access = sandboxAccess, let anchor = sidebar?.sectionButton(.sandbox) ?? sidebar?.view else { return }
        accessPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.show(.hosting(SandboxAccessPopover(access: access)), relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        accessPopover = popover
    }

    /// Add Account…: which Claude account, and where it runs. A new account
    /// is signed in to next.
    func addSection() {
        guard let workspace, let host = window?.contentViewController else { return }
        weak var sheet: NSViewController?
        let view = AddSectionView(
            choices: AddSectionChoices(workspace), profile: workspace.rootProfile,
            path: workspace.rootURL.path(percentEncoded: false).tildeAbbreviated,
            onAdd: { [weak self] place in
                sheet?.dismiss(nil)
                guard let self, let workspace = self.workspace else { return }
                workspace.addSection(place)
                if place.account != nil, ClaudeAccounts.email(place.account, home: workspace.home, afresh: true) == nil {
                    self.signInToClaude(account: place.account)
                }
            },
            onCancel: { sheet?.dismiss(nil) })
        let controller = NSHostingController(rootView: view)
        sheet = controller
        host.presentAsSheet(controller)
    }

    /// A terminal where Claude signs in: `account` on this Mac (nil: the Mac's
    /// own), or from inside `sandbox` (sbx keeps that one for every sandbox).
    func signInToClaude(account: String?, sandbox: String? = nil) {
        guard let theme, let workspace else { return }
        let key = sandbox.map { "sandbox/" + $0 } ?? "mac/" + (account ?? "")
        if let open = signInTerminals[key] { return open.focus() }
        let home = workspace.home
        let terminal = HostTerminalWindowController(
            title: sandbox == nil ? "Sign In — \(account ?? "This Mac’s Claude")" : "Sign In — All Sandboxes",
            scriptBody: sandbox.map { ClaudeAccounts.signInScript(sandbox: $0, home: home) }
                ?? ClaudeAccounts.signInScript(account: account, home: home),
            workingDirectory: home.path(percentEncoded: false), theme: theme, look: workspace.$rootProfile)
        terminal.onClose = { [weak self] in
            self?.signInTerminals[key] = nil
            // Who it is now, in the sidebar.
            if sandbox == nil { _ = ClaudeAccounts.email(account, home: home, afresh: true) }
            self?.sidebar?.refreshSections()
        }
        signInTerminals[key] = terminal
        terminal.focus()
    }

    /// Start again the sessions this window's panes show in `agent`'s sandbox.
    private func restartSessions(inSandboxOf agent: AgentKind) {
        guard let workspace, let detail else { return }
        for pane in detail.panes {
            guard let id = pane.shownSession, let session = workspace.session(id: id), !workspace.runsOnMac(session),
                  session.containerAgentKind == agent else { continue }
            pane.headerRestartClicked()
        }
    }
}

